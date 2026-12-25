# frozen_string_literal: true

module ScheduledActions
  class ExecutorService
    attr_reader :scheduled_action

    def initialize(scheduled_action)
      @scheduled_action = scheduled_action
    end

    def execute(execution_attempt_expected: nil)
      Rails.logger.info "ExecutorService.execute: Checking scheduled_action #{scheduled_action.id}"
      Rails.logger.info "  - scheduled? #{scheduled_action.scheduled?}"
      Rails.logger.info "  - scheduled_for: #{scheduled_action.scheduled_for}, Time.current: #{Time.current}"

      return false unless reserve_execution(execution_attempt_expected)

      begin
        start_time = Time.current
        result = if scheduled_action.creator
                   execute_action
                 else
                   { success: false, error: 'O criador da ação foi removido; a ação não foi executada.', no_retry: true }
                 end
        execution_time_ms = ((Time.current - start_time) * 1000).to_i

        if result[:success]
          begin
            if result[:completed]
              after_delivery(result, execution_time_ms)
            else
              complete_after_delivery(result, execution_time_ms)
            end
          rescue StandardError => e
            Rails.logger.error "Delivery succeeded but completion persistence failed for scheduled action #{scheduled_action.id}: #{e.class}: #{e.message}"
          end
          true
        else
          log_execution(result, execution_time_ms, 'failed')
          handle_failure(result[:error], uncertain: result[:uncertain], no_retry: result[:no_retry]) unless result[:failure_handled]
          false
        end
      rescue StandardError => e
        execution_time_ms = ((Time.current - start_time) * 1000).to_i
        uncertain = uncertain_delivery_error?(e)
        log_execution({ success: false, error: e.message }, execution_time_ms, 'error')
        handle_failure(e, uncertain: uncertain)
        false
      end
    end

    private

    def reserve_execution(execution_attempt_expected)
      relation = ScheduledAction.where(id: scheduled_action.id)
      if execution_attempt_expected.nil?
        relation = relation.where(status: 'scheduled').where('scheduled_for <= ?', Time.current)
      else
        relation = relation.where(status: 'failed', execution_attempt: execution_attempt_expected)
                           .where('retry_count < max_retries')
      end
      reserved = false
      ScheduledAction.transaction do
        changed = relation.update_all(status: 'executing', updated_at: Time.current,
                                      execution_attempt: Arel.sql('execution_attempt + 1'))
        if changed == 1
          scheduled_action.reload
          @execution_attempt = scheduled_action.execution_attempt
          reserved = true
        end
      end
      reserved
    end

    def owns_execution?
      ScheduledAction.exists?(id: scheduled_action.id, status: 'executing', execution_attempt: @execution_attempt)
    end

    def with_execution_lock
      result = nil
      locked = ScheduledAction.find(scheduled_action.id)
      locked.with_lock do
        if locked.status == 'executing' && locked.execution_attempt == @execution_attempt
          result = yield locked
        else
          result = { success: false, error: 'Execution no longer owns the action', uncertain: true }
        end
      end
      result
    end

    def ownership_lost
      { success: false, error: 'Execution no longer owns the action', uncertain: true }
    end

    def complete_after_delivery(result, execution_time_ms)
      # Once the channel accepted the operation, no post-send failure may make it retryable.
      changed = ScheduledAction.where(id: scheduled_action.id, execution_attempt: @execution_attempt)
                     .where("status = 'executing' OR (status = 'failed' AND retry_count = max_retries)")
                     .update_all(status: 'completed', executed_at: Time.current, error_message: nil,
                                 updated_at: Time.current)
      if changed.zero?
        Rails.logger.warn "Scheduled action #{scheduled_action.id} was delivered after its execution state changed"
        return false
      end

      after_delivery(result, execution_time_ms)
    end

    def after_delivery(result, execution_time_ms)
      scheduled_action.reload
      safely_after_delivery('execution log') { log_execution(result, execution_time_ms, 'completed') }
      safely_after_delivery('next occurrence') { create_next_occurrence_if_recurring }
      safely_after_delivery('success notification') { notify_success }
      true
    end

    def safely_after_delivery(operation)
      yield
    rescue StandardError => e
      Rails.logger.error "Post-delivery #{operation} failed for scheduled action #{scheduled_action.id}: #{e.class}: #{e.message}"
    end

    def delivery_committed?
      @delivery_record&.id.present? && @delivery_record.class.exists?(@delivery_record.id) &&
        ScheduledAction.exists?(id: scheduled_action.id, status: 'completed', execution_attempt: @execution_attempt)
    end

    def persist_delivery
      with_execution_lock do |locked|
        @delivery_record.save!
        locked.update_columns(status: 'completed', executed_at: Time.current, error_message: nil, updated_at: Time.current)
        { success: true, completed: true }
      end
    end

    def uncertain_delivery_error?(error)
      return false if error.is_a?(Net::OpenTimeout)

      [Net::ReadTimeout, Net::WriteTimeout, EOFError, IOError, Errno::ECONNRESET, Errno::EPIPE].any? do |type|
        error.is_a?(type)
      end
    end

    def failure_message(error, uncertain: false)
      return error.to_s unless uncertain

      "A resposta foi interrompida; a entrega pode ter ocorrido. Não haverá nova tentativa automática. (#{error})"
    end

    def execute_action
      case scheduled_action.action_type
      when 'send_message'
        execute_send_message
      when 'execute_webhook'
        execute_webhook
      when 'create_task'
        execute_create_task
      else
        { success: false, error: "Unknown action type: #{scheduled_action.action_type}. Supported types: send_message, execute_webhook, create_task" }
      end
    end

    # Unified send_message handler that supports: whatsapp, sms, email, telegram
    def execute_send_message
      return { success: false, error: 'Contact not found' } unless scheduled_action.contact

      channel = scheduled_action.payload['channel']

      # If no channel specified, try to use existing conversation (legacy behavior)
      unless channel
        return execute_send_message_to_conversation
      end

      case channel.downcase
      when 'email'
        execute_send_message_email
      when 'whatsapp', 'sms', 'telegram'
        execute_send_message_channel(channel.downcase)
      else
        { success: false, error: "Unknown channel: #{channel}" }
      end
    rescue StandardError => e
      { success: false, error: e.message, uncertain: uncertain_delivery_error?(e) }
    end

    # Legacy behavior: send to existing conversation
    def execute_send_message_to_conversation
      conversation = scheduled_action.conversation

      unless conversation
        if scheduled_action.contact
          conversation = scheduled_action.contact.conversations.where(status: :open).order(created_at: :desc).first
        end
      end

      return { success: false, error: 'No conversation found for contact' } unless conversation
      return { success: false, error: 'Conversation does not belong to contact' } if scheduled_action.contact_id && conversation.contact_id != scheduled_action.contact_id

      message_params = {
        inbox_id: conversation.inbox_id,
        conversation_id: conversation.id,
        content: scheduled_action.payload['message'] || scheduled_action.payload['content'],
        message_type: :outgoing,
        private: scheduled_action.payload['private'] || false,
        sender: scheduled_action.creator
      }

      @delivery_record = conversation.messages.build(message_params)
      persist_message
    end

    # Unified channel message handler for WhatsApp, SMS, and Telegram
    def execute_send_message_channel(channel)
      message = scheduled_action.payload['message']
      return { success: false, error: 'Message not provided' } if message.blank?

      # Get channel configuration
      config = channel_config(channel)
      return config if config.is_a?(Hash) && config[:success] == false

      inbox = config[:inbox]
      source_id = config[:source_id]

      # Validate source_id was generated/found
      return { success: false, error: "Could not determine contact identifier for #{channel}" } if source_id.blank?

      # Get or create contact_inbox
      contact_inbox = find_or_create_contact_inbox(inbox, source_id)
      return contact_inbox if contact_inbox.is_a?(Hash) && contact_inbox[:success] == false

      # Get or create conversation
      conversation = find_or_create_conversation(inbox, contact_inbox)
      return conversation if conversation.is_a?(Hash) && conversation[:success] == false

      # Create message
      @delivery_record = conversation.messages.build(
        content: message,
        message_type: :outgoing,
        sender_id: scheduled_action.created_by,
        inbox_id: inbox.id,
        conversation_id: conversation.id
      )
      persist_message
    end

    # Subscribe through the outer transaction's commit: Message enqueues in after_commit.
    def persist_message
      connection = ScheduledAction.connection
      if connection.transaction_open? && connection.current_transaction.joinable?
        return { success: false, error: 'Cannot send a message inside an existing transaction' }
      end

      enqueued = false
      enqueue_attempted = false
      enqueue_error = nil
      subscriber = lambda do |_name, _start, _finish, _id, payload|
        job = payload[:job]
        next unless job.is_a?(SendReplyJob) && job.arguments.first.to_s == @delivery_record.id.to_s

        enqueue_attempted = true
        if payload[:exception] || payload[:aborted] || !job.successfully_enqueued?
          enqueue_error = payload[:exception]&.last || 'Enfileiramento abortado ou não confirmado'
        else
          enqueued = true
        end
      end
      subscription = ActiveSupport::Notifications.subscribe('enqueue.active_job', subscriber)
      begin
        result = persist_delivery
        return result unless result[:success]
      rescue StandardError => e
        raise unless delivery_committed?

        Rails.logger.warn "Message #{@delivery_record.id} committed with callback error: #{e.class}"
      ensure
        ActiveSupport::Notifications.unsubscribe(subscription)
      end

      unless enqueued
        begin
          raise enqueue_error if enqueue_attempted

          job = SendReplyJob.perform_later(@delivery_record.id)
          raise 'SendReplyJob was not enqueued' unless job && job.successfully_enqueued?
        rescue StandardError => e
          error = "A mensagem está na conversa; o envio pode ter ocorrido, mas não foi possível confirmar a fila: #{e.message}"
          changed = ScheduledAction.where(id: scheduled_action.id, status: 'completed', execution_attempt: @execution_attempt)
                                   .update_all(status: 'failed', retry_count: scheduled_action.max_retries,
                                               error_message: error, executed_at: nil, updated_at: Time.current)
          if changed == 1
            scheduled_action.reload
            notify_failure
          end
          return { success: false, error: error, failure_handled: true }
        end
      end
      { success: true, completed: true, data: { message_id: @delivery_record.id } }
    end

    # Get channel-specific configuration
    def channel_config(channel)
      case channel
      when 'whatsapp'
        {
          inbox: whatsapp_inbox,
          error_msg: 'WhatsApp not configured for this account',
          source_id: whatsapp_source_id
        }
      when 'sms'
        {
          inbox: Inbox.where(channel_type: 'Channel::Sms').first,
          error_msg: 'SMS not configured for this account',
          source_id: sms_source_id
        }
      when 'telegram'
        {
          inbox: Inbox.where(channel_type: 'Channel::Telegram').first,
          error_msg: 'Telegram not configured for this account',
          source_id: telegram_source_id
        }
      else
        { success: false, error: "Unknown channel: #{channel}" }
      end.tap do |config|
        next if config[:success] == false

        if config[:inbox].blank?
          return { success: false, error: config[:error_msg] }
        end
      end
    end

    # Generate WhatsApp source_id from phone number
    def whatsapp_source_id
      phone = scheduled_action.contact.phone_number
      return nil if phone.blank?

      phone.delete('+').to_s
    end

    def whatsapp_inbox
      Inbox.find_by(channel_type: 'Channel::Whatsapp') ||
        Inbox.find_by(channel_type: 'Channel::WhatsappCloud')
    end

    # Generate SMS source_id from phone number
    def sms_source_id
      phone = scheduled_action.contact.phone_number
      return nil if phone.blank?

      phone
    end

    # Generate Telegram source_id
    # For Telegram, we reuse existing contact_inbox or generate a new UUID
    def telegram_source_id
      # Check if contact already has a Telegram contact_inbox
      telegram_inbox = Inbox.where(channel_type: 'Channel::Telegram').first
      return nil if telegram_inbox.blank?

      existing = scheduled_action.contact.contact_inboxes.find_by(inbox_id: telegram_inbox.id)
      return existing.source_id if existing.present?

      # Generate new UUID for new contact-inbox pair
      SecureRandom.uuid
    end

    # Find or create contact_inbox for a channel
    def find_or_create_contact_inbox(inbox, source_id)
      contact_inbox = ContactInbox.find_by(
        inbox_id: inbox.id,
        source_id: source_id
      )

      unless contact_inbox
        contact_inbox = ContactInbox.create!(
          inbox_id: inbox.id,
          contact_id: scheduled_action.contact_id,
          source_id: source_id
        )
      end

      contact_inbox
    rescue ActiveRecord::RecordInvalid => e
      { success: false, error: "Failed to create contact inbox: #{e.message}" }
    end

    # Find or create conversation for a contact in an inbox
    def find_or_create_conversation(inbox, contact_inbox)
      conversation = inbox.conversations.find_by(contact_id: scheduled_action.contact_id)

      unless conversation
        conversation = inbox.conversations.create!(
          contact_id: scheduled_action.contact_id,
          contact_inbox_id: contact_inbox.id
        )
      end

      conversation
    rescue ActiveRecord::RecordInvalid => e
      { success: false, error: "Failed to create conversation: #{e.message}" }
    end

    # Send Email via send_message with email channel
    def execute_send_message_email
      return { success: false, error: 'Email address not found' } unless scheduled_action.contact.email

      subject = scheduled_action.payload['subject']
      message = scheduled_action.payload['message']
      from = scheduled_action.payload['from'] || ENV.fetch('MAILER_SENDER_EMAIL', 'noreply@example.com')

      return { success: false, error: 'Subject not provided' } if subject.blank?
      return { success: false, error: 'Message not provided' } if message.blank?

      # Send email using ActionMailer
      return ownership_lost unless owns_execution?

      ScheduledActionMailer.send_email(
        to: scheduled_action.contact.email,
        subject: subject,
        body: message,
        from: from,
        contact_id: scheduled_action.contact_id
      ).deliver_now

      { success: true, data: { email: scheduled_action.contact.email, subject: subject } }
    end

    def execute_webhook
      webhook_url = scheduled_action.payload['webhook_url']
      return { success: false, error: 'Webhook URL not provided' } if webhook_url.blank?

      payload = scheduled_action.payload['data'] || {}
      headers = scheduled_action.payload['headers'] || { 'Content-Type' => 'application/json' }
      method = (scheduled_action.payload['webhook_method'] || scheduled_action.payload['method'] || 'POST').upcase
      return { success: false, error: "Unsupported webhook method: #{method}" } unless %w[GET POST PUT DELETE].include?(method)

      options = { headers: headers, timeout: 30 }
      options[:body] = payload.to_json unless method == 'GET'
      options[:max_retries] = 0
      return ownership_lost unless owns_execution?

      response = HTTParty.send(method.downcase.to_sym, webhook_url, **options)

      if response.success?
        { success: true, data: { status: response.code, body: response.body } }
      else
        { success: false, error: "Webhook failed with status #{response.code}" }
      end
    rescue StandardError => e
      { success: false, error: e.message, uncertain: uncertain_delivery_error?(e) }
    end

    def execute_create_task
      return { success: false, error: 'Contact not found' } unless scheduled_action.contact

      title = scheduled_action.payload['task_title'] || scheduled_action.payload['title']
      return { success: false, error: 'Task title not provided' } if title.blank?

      description = scheduled_action.payload['task_description'] || scheduled_action.payload['description']
      due_date = scheduled_action.payload['due_date']
      assigned_to_id = scheduled_action.payload['assigned_to'] || scheduled_action.created_by
      item = resolve_task_pipeline_item
      return { success: false, error: item[:error] } if item.is_a?(Hash)

      @delivery_record = PipelineTask.new(
        pipeline_item: item,
        title: title,
        description: description,
        due_date: due_date,
        task_type: :follow_up,
        created_by: scheduled_action.creator,
        assigned_to_id: assigned_to_id
      )
      result = persist_delivery
      return result unless result[:success]

      result.merge(data: { task_id: @delivery_record.id, title: @delivery_record.title })
    rescue StandardError => e
      return { success: true, completed: true, data: { task_id: @delivery_record.id } } if delivery_committed?

      { success: false, error: e.message }
    end

    def resolve_task_pipeline_item
      visible = Pipeline.accessible_by(scheduled_action.creator).active.select(:id)
      active_items = PipelineItem.active.left_joins(:conversation).joins(:pipeline)
                                 .where(pipeline_id: visible)
                                 .where('pipeline_items.contact_id = :contact_id OR conversations.contact_id = :contact_id', contact_id: scheduled_action.contact_id)
      explicit_id = scheduled_action.payload['pipeline_item_id']
      if explicit_id.present?
        item = active_items.find_by(id: explicit_id)
        return { error: 'Selected business is not active for this contact' } unless item

        return item
      end
      return { error: 'No active business exists for this contact' } if active_items.none?
      return { error: 'More than one active business exists; choose one' } if active_items.count > 1

      active_items.first
    end

    def handle_failure(error, uncertain: false, no_retry: false)
      next_count = uncertain || no_retry ? scheduled_action.max_retries : scheduled_action.retry_count + 1
      changed = ScheduledAction.where(id: scheduled_action.id, status: 'executing', execution_attempt: @execution_attempt)
                               .update_all(status: 'failed', retry_count: next_count, updated_at: Time.current,
                                           error_message: failure_message(error, uncertain: uncertain))
      # Another execution owns the action now: failing or requeueing it here would send it again.
      if changed.zero?
        Rails.logger.warn "Scheduled action #{scheduled_action.id} failed after its execution state changed"
        return
      end

      scheduled_action.reload

      if scheduled_action.can_retry?
        begin
          job = ScheduledActionsProcessorJob.set(wait: calculate_retry_delay).perform_later(scheduled_action.id, @execution_attempt)
          raise 'Enfileiramento abortado ou não confirmado' unless job && job.successfully_enqueued?
        rescue StandardError => e
          message = "Não foi possível agendar nova tentativa: #{e.message}. Erro original: #{error}"
          changed = ScheduledAction.where(id: scheduled_action.id, status: 'failed', execution_attempt: @execution_attempt,
                                          retry_count: scheduled_action.retry_count)
                                   .update_all(retry_count: scheduled_action.max_retries, error_message: message,
                                               updated_at: Time.current)
          if changed == 1
            scheduled_action.reload
            notify_failure
          end
          return
        end
        notify_retry
      else
        notify_failure
      end
    end

    def calculate_retry_delay
      # Exponential backoff: 5min, 15min, 30min
      case scheduled_action.retry_count
      when 1
        5.minutes
      when 2
        15.minutes
      else
        30.minutes
      end
    end

    def create_next_occurrence_if_recurring
      scheduled_action.create_next_occurrence if scheduled_action.recurring?
    end

    def notify_success
      return unless scheduled_action.notify_user_id

      ScheduledActions::NotificationService.notify_on_success(
        scheduled_action
      )
    end

    def notify_retry
      return unless scheduled_action.notify_user_id

      ScheduledActions::NotificationService.notify_on_retry(scheduled_action)
    rescue StandardError => e
      Rails.logger.error "Retry notification failed for scheduled action #{scheduled_action.id}: #{e.class}: #{e.message}"
    end

    def notify_failure
      return unless scheduled_action.notify_user_id

      ScheduledActions::NotificationService.notify_on_failure(scheduled_action, scheduled_action.error_message)
    rescue StandardError => e
      Rails.logger.error "Failure notification failed for scheduled action #{scheduled_action.id}: #{e.class}: #{e.message}"
    end

    def log_execution(result, execution_time_ms, status)
      message = if result.is_a?(Hash)
                  result[:error] || result[:data]&.to_s
                else
                  result.to_s
                end

      ScheduledActionExecutionLog.create!(
        scheduled_action: scheduled_action,
        status: status,
        result_message: message,
        error_details: result.is_a?(Hash) && result[:error] ? { error: result[:error] } : {},
        retry_count: scheduled_action.retry_count,
        execution_time_ms: execution_time_ms,
        execution_log: "Execution status: #{status}"
      )
    rescue StandardError => e
      Rails.logger.error "Failed to log execution for action #{scheduled_action.id}: #{e.message}"
    end
  end
end
