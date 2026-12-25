# frozen_string_literal: true

class Api::V1::ScheduledActionsController < Api::V1::BaseController
  before_action :set_scheduled_action, only: [:show, :update, :destroy, :retry]
  before_action :check_authorization, only: [:update, :destroy]
  before_action :check_retry_permission!, only: [:retry]
  before_action :authorize_create, only: [:create]

  def index
    if params.key?(:project_task_id)
      project_task_id = params[:project_task_id]
      unless project_task_id.is_a?(String) && project_task_id.strip.present?
        return error_response(
          ApiErrorCodes::VALIDATION_ERROR,
          'project_task_id must be a non-empty string',
          status: :unprocessable_entity
        )
      end
    end

    @scheduled_actions = fetch_scheduled_actions
    apply_pagination
    
    paginated_response(
      data: ScheduledActionSerializer.serialize_collection(@scheduled_actions),
      collection: @scheduled_actions
    )
  end

  def show
    success_response(
      data: ScheduledActionSerializer.serialize(@scheduled_action),
      message: 'Scheduled action retrieved successfully'
    )
  end

  def create
    key = request.headers['Idempotency-Key']
    if !key.nil? && !(1..200).cover?(key.length)
      return error_response(ApiErrorCodes::VALIDATION_ERROR, 'Invalid Idempotency-Key', status: :unprocessable_entity)
    end
    @scheduled_action = ScheduledAction.new(scheduled_action_params)

    # Set created_by - use current_user if available, otherwise use a system user for service token auth
    if current_user.present?
      @scheduled_action.created_by = current_user.id
    elsif service_authenticated?
      # For service-to-service calls, find a system user or first global admin
      system_user = User.find_by(email: 'system@evoai.app')
      if system_user
        @scheduled_action.created_by = system_user.id
        Rails.logger.info "ScheduledAction: Using system user #{system_user.id} (#{system_user.class.name}) for service token auth"
      else
        Rails.logger.error "ScheduledAction: No system user or global admin found for service token auth"
        error_response(
          ApiErrorCodes::INTERNAL_ERROR,
          'No system user available for service token authentication'
        )
        return
      end
    end

    if key
      fingerprint = Digest::SHA256.hexdigest(JSON.generate(canonical_idempotency_body(params.require(:scheduled_action).to_unsafe_h)))
      @scheduled_action.idempotency_key = key
      @scheduled_action.idempotency_fingerprint = fingerprint
      # SQL binds include both private fields; silence them for lookup and insert.
      existing = ActiveRecord::Base.logger.silence do
        ScheduledAction.find_by(created_by: @scheduled_action.created_by, idempotency_key: key)
      end
      return idempotent_response(existing, fingerprint) if existing
    end

    saved = task_target_visible?(@scheduled_action) && if key
      begin
        ActiveRecord::Base.logger.silence do
          ScheduledAction.transaction(requires_new: true) { @scheduled_action.save }
        end
      rescue ActiveRecord::RecordNotUnique
        existing = ActiveRecord::Base.logger.silence do
          ScheduledAction.find_by(created_by: @scheduled_action.created_by, idempotency_key: key)
        end
        raise unless existing

        return idempotent_response(existing, fingerprint)
      end
    else
      @scheduled_action.save
    end

    if saved
      success_response(
        data: ScheduledActionSerializer.serialize(@scheduled_action),
        message: 'Scheduled action created successfully',
        status: :created
      )
    else
      Rails.logger.error "ScheduledAction validation failed: #{@scheduled_action.errors.full_messages.join(', ')}"
      error_response(
        ApiErrorCodes::VALIDATION_ERROR,
        'Scheduled action validation failed',
        details: @scheduled_action.errors,
        status: :unprocessable_entity
      )
    end
  rescue StandardError => e
    if key
      Rails.logger.error "ScheduledAction creation error: #{e.class}"
    else
      Rails.logger.error "ScheduledAction creation error: #{e.class} - #{e.message}\n#{e.backtrace.join("\n")}"
    end
    error_response(
      ApiErrorCodes::INTERNAL_ERROR,
      key ? 'Scheduled action creation failed' : e.message,
      status: :internal_server_error
    )
  end

  def update
    return invalid_execution_attempt_response if invalid_execution_attempt?

    result = nil
    @scheduled_action.with_lock do
      if execution_attempt_changed?
        result = :changed
      elsif !%w[scheduled failed].include?(@scheduled_action.status)
        result = :not_editable
      elsif @scheduled_action.failed? && !future_scheduled_for_param?
        result = :invalid_schedule
      else
        attrs = scheduled_action_update_params.to_h
        if attrs.key?('contact_id') && attrs['contact_id'] != @scheduled_action.contact_id
          attrs['conversation_id'] = nil
        end
        attrs = attrs.merge(status: 'scheduled', retry_count: 0, error_message: nil) if @scheduled_action.failed?
        attrs['execution_attempt'] = @scheduled_action.execution_attempt + 1
        @scheduled_action.assign_attributes(attrs)
        result = task_target_visible?(@scheduled_action) && @scheduled_action.save ? :ok : :invalid
      end
    end
    return scheduled_action_error('ACTION_CHANGED', 'Scheduled action has changed', 409) if result == :changed
    return scheduled_action_error('ACTION_NOT_EDITABLE', 'Scheduled action cannot be edited', 422) if result == :not_editable
    return error_response(ApiErrorCodes::VALIDATION_ERROR, 'A future scheduled_for is required', status: :unprocessable_entity) if result == :invalid_schedule

    if result == :ok
      success_response(
        data: ScheduledActionSerializer.serialize(@scheduled_action),
        message: 'Scheduled action updated successfully'
      )
    else
      error_response(
        ApiErrorCodes::VALIDATION_ERROR,
        'Scheduled action validation failed',
        details: @scheduled_action.errors,
        status: :unprocessable_entity
      )
    end
  end

  def destroy
    editable = false
    @scheduled_action.with_lock do
      editable = %w[scheduled failed].include?(@scheduled_action.status)
      @scheduled_action.update!(status: 'cancelled') if editable
    end
    return scheduled_action_error('ACTION_NOT_EDITABLE', 'Scheduled action cannot be cancelled', 422) unless editable
    
    success_response(
      data: nil,
      message: 'Scheduled action cancelled successfully'
    )
  rescue StandardError => e
    error_response(
      ApiErrorCodes::INTERNAL_ERROR,
      e.message
    )
  end

  def retry
    return invalid_execution_attempt_response if invalid_execution_attempt?

    outcome = nil
    @scheduled_action.with_lock do
      if execution_attempt_changed?
        outcome = :changed
      elsif !@scheduled_action.failed?
        outcome = :not_retryable
      else
        @scheduled_action.update!(status: 'scheduled', retry_count: 0, error_message: nil,
                                  execution_attempt: @scheduled_action.execution_attempt + 1)
        outcome = :ok
      end
    end
    return scheduled_action_error('ACTION_CHANGED', 'Scheduled action has changed', 409) if outcome == :changed
    return scheduled_action_error('ACTION_NOT_RETRYABLE', 'Only failed actions can be retried', 422) if outcome == :not_retryable

    begin
      job = ScheduledActionsProcessorJob.perform_later(@scheduled_action.id)
      Rails.logger.error "Scheduled action #{@scheduled_action.id} retry enqueue was aborted; cron will retry" unless job
    rescue StandardError => e
      Rails.logger.error "Scheduled action #{@scheduled_action.id} retry enqueue failed (#{e.class}); cron will retry"
    end
    success_response(data: ScheduledActionSerializer.serialize(@scheduled_action), message: 'Scheduled action queued for retry')
  end

  def task_targets
    contact = Contact.find_by(id: params[:contact_id])
    return error_response('CONTACT_NOT_FOUND', 'Contact not found', status: :not_found) unless contact

    visible_pipelines = policy_scope(Pipeline).active
    items = PipelineItem.active.left_joins(:conversation).joins(:pipeline)
                        .where(pipeline_id: visible_pipelines.select(:id))
                        .where('pipeline_items.contact_id = :contact_id OR conversations.contact_id = :contact_id', contact_id: contact.id)
    data = items.includes(:pipeline, :pipeline_stage).distinct.map do |item|
      { pipeline_item_id: item.id, pipeline_id: item.pipeline_id, pipeline_name: item.pipeline.name,
        stage_name: item.pipeline_stage&.name }
    end
    success_response(data: data)
  end

  def by_deal
    deal_id = params[:deal_id]
    @scheduled_actions = ScheduledAction.all
                                .for_deal(deal_id)
                                .by_scheduled_time
    apply_pagination

    paginated_response(
      data: ScheduledActionSerializer.serialize_collection(@scheduled_actions),
      collection: @scheduled_actions,
      message: 'Scheduled actions retrieved successfully'
    )
  end

  def by_contact
    contact_id = params[:contact_id]
    @scheduled_actions = ScheduledAction.all
                                .for_contact(contact_id)
                                .by_scheduled_time
    apply_pagination

    paginated_response(
      data: ScheduledActionSerializer.serialize_collection(@scheduled_actions),
      collection: @scheduled_actions,
      message: 'Scheduled actions retrieved successfully'
    )
  end

  private

  def invalid_execution_attempt?
    params.key?(:execution_attempt) && !params[:execution_attempt].is_a?(Integer)
  end

  def invalid_execution_attempt_response
    error_response(ApiErrorCodes::VALIDATION_ERROR, 'execution_attempt must be an integer', status: :unprocessable_entity)
  end

  def execution_attempt_changed?
    params.key?(:execution_attempt) && params[:execution_attempt] != @scheduled_action.execution_attempt
  end

  def canonical_idempotency_body(value)
    case value
    when Hash
      value.keys.sort.each_with_object({}) { |key, result| result[key] = canonical_idempotency_body(value[key]) }
    when Array
      value.map { |item| canonical_idempotency_body(item) }
    else
      value
    end
  end

  def idempotent_response(action, fingerprint)
    if action.idempotency_fingerprint != fingerprint
      return scheduled_action_error('IDEMPOTENCY_KEY_REUSED', 'Idempotency-Key was reused with a different body', 409)
    end

    success_response(data: ScheduledActionSerializer.serialize(action), message: 'Scheduled action retrieved successfully')
  end

  def task_target_visible?(action)
    item_id = action.payload.is_a?(Hash) && action.payload['pipeline_item_id']
    return true unless action.action_type == 'create_task' && item_id.present?
    return true if PipelineItem.where(id: item_id, pipeline_id: policy_scope(Pipeline).select(:id)).exists?

    action.errors.add(:payload, 'business is not visible')
    false
  end

  def set_scheduled_action
    @scheduled_action = ScheduledAction.find(params[:id])
  end

  def check_authorization
    authorize @scheduled_action
  end

  def check_retry_permission!
    authorize @scheduled_action, :retry?
  rescue Pundit::NotAuthorizedError
    error_response(ApiErrorCodes::FORBIDDEN, 'You are not authorized to retry this action', status: :forbidden)
  end

  # Authorized in a before_action (not inside #create) so the policy denial
  # surfaces as an authorization error instead of being swallowed by the
  # action's own rescue StandardError and reported as a 500.
  def authorize_create
    authorize ScheduledAction unless service_authenticated?
  end

  def fetch_scheduled_actions
    actions = ScheduledAction.all
    actions = actions.where(process_run_id: params[:process_run_id]) if params[:process_run_id].present?
    if params.key?(:project_task_id)
      actions = actions.where(project_task_id: params[:project_task_id].strip)
    end

    # Filter by status
    actions = actions.by_status(params[:status]) if params[:status].present?

    # Filter by action type
    actions = actions.by_action_type(params[:action_type]) if params[:action_type].present?

    # Filter by deal
    actions = actions.for_deal(params[:deal_id]) if params[:deal_id].present?

    # Filter by contact
    actions = actions.for_contact(params[:contact_id]) if params[:contact_id].present?

    # Filter by conversation
    actions = actions.for_conversation(params[:conversation_id]) if params[:conversation_id].present?

    # Filter by date range
    if params[:scheduled_from].present?
      actions = actions.where('scheduled_for >= ?', params[:scheduled_from])
    end

    if params[:scheduled_to].present?
      actions = actions.where('scheduled_for <= ?', params[:scheduled_to])
    end

    # Sort
    actions = if params[:sort] == 'recent'
                actions.recent
              else
                actions.by_scheduled_time
              end

    actions
  end

  def scheduled_action_params
    params.require(:scheduled_action).permit(
      :deal_id,
      :contact_id,
      :conversation_id,
      :process_run_id,
      :process_run_step_id,
      :project_task_id,
      :project_task_column_id,
      :project_task_column_name,
      :action_type,
      :scheduled_for,
      :template_id,
      :max_retries,
      :recurrence_type,
      payload: {},
      recurrence_config: {}
    )
  end

  def scheduled_action_update_params
    params.require(:scheduled_action).permit(
      :contact_id,
      :action_type,
      :scheduled_for,
      :max_retries,
      :recurrence_type,
      payload: {},
      recurrence_config: {}
    )
  end

  def scheduled_action_error(code, message, status)
    error_response(code, message, status: status)
  end

  def future_scheduled_for_param?
    value = scheduled_action_update_params[:scheduled_for]
    value.present? && Time.zone.parse(value.to_s)&.future?
  rescue ArgumentError, TypeError
    false
  end

end

