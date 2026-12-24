# frozen_string_literal: true

module Ritmo
  # Mensagem de entrada (`incoming`) vira `track` `MESSAGE_RECEIVED` no Rítmo
  # (decisão D8), com `userId = "crm:<contact_id>"`. Mensagens de saída, notas
  # privadas e mensagens de atividade não são enviadas: para o Rítmo só importa
  # que o contato respondeu.
  #
  # O conteúdo da mensagem nunca sai daqui (PII): as propriedades levam só os
  # dados da conversa (reaproveitados do listener de conversa), o id da mensagem
  # no CRM, o tipo de conteúdo e se há anexos.
  #
  # Gate, worker e formato do evento são os mesmos da C2 (`RITMO_ENABLED`,
  # `Ritmo::PublishEventWorker` e `Ritmo::EventId`).
  class MessageEventsListener
    INCOMING = 'incoming'
    EVENT_NAME = 'MESSAGE_RECEIVED'

    def message_created(data)
      return if data.respond_to?(:data)

      message = unpack(data)[:message]
      return log_missing_message unless message
      return unless trackable?(message)

      conversation = message.conversation
      return log_missing_conversation(message) unless conversation
      return log_missing_contact(message, conversation) if conversation.contact_id.blank?

      enqueue(message, conversation)
    rescue StandardError => e
      log_failure(__method__, e)
    end

    def message_updated(data)
      return if data.respond_to?(:data)

      event_data = unpack(data)
      message = event_data[:message]
      return unless message && enabled?

      changed = event_data[:changed_attributes] || {}
      return unless changed.key?(:status) || changed.key?('status')

      ritmo = message.additional_attributes.to_h['ritmo'] || message.additional_attributes.to_h[:ritmo]
      return unless ritmo.is_a?(Hash)

      status = message.status.to_s
      event = { 'delivered' => 'RTWhatsappDelivered', 'read' => 'RTWhatsappRead', 'failed' => 'RTWhatsappFailed' }[status]
      return unless event

      conversation = message.conversation
      return unless conversation&.contact_id.present?

      properties = {
        messageId: ritmo['message_id'] || ritmo[:message_id], workspaceId: ritmo['workspace_id'] || ritmo[:workspace_id],
        journeyId: ritmo['journey_id'] || ritmo[:journey_id], nodeId: ritmo['node_id'] || ritmo[:node_id],
        templateId: ritmo['template_id'] || ritmo[:template_id],
        broadcastId: ritmo['broadcast_id'] || ritmo[:broadcast_id] || ritmo['broadcastId'] || ritmo[:broadcastId],
        crmMessageId: message.id,
        conversationId: conversation.id, inboxId: conversation.inbox_id
      }
      properties[:failureReason] = message.external_error if status == 'failed' && message.respond_to?(:external_error)
      occurred_at = message.updated_at || Time.zone.now
      payload = {
        userId: "crm:#{conversation.contact_id}", event: event, properties: properties.compact,
        timestamp: occurred_at.utc.iso8601,
        messageId: Ritmo::EventId.uuid_v5("#{ritmo['message_id'] || ritmo[:message_id]}:#{status}")
      }
      Ritmo::PublishEventWorker.perform_async('track', JSON.parse(payload.to_json))
    rescue StandardError => e
      log_failure(__method__, e)
    end

    # Bulk Evolution Go receipts publish this Wisper event directly because
    # they use update_all and bypass Message callbacks.
    def message_status_changed(data)
      event_data = unpack(data)
      return unless event_data[:message]
      # StatusUpdateService also emits message_updated after update!, which this
      # listener already handles. Only handle publisher events for update_all
      # rows (freshly queried records have no saved status change).
      return if event_data[:message].saved_change_to_status?

      message_updated(
        message: event_data[:message],
        changed_attributes: { status: [event_data[:previous_status], event_data[:status]] }
      )
    rescue StandardError => e
      log_failure(__method__, e)
    end

    private

    def unpack(data)
      data[:data] || data
    end

    def trackable?(message)
      enabled? && incoming?(message) && !private_note?(message)
    end

    def incoming?(message)
      message.message_type.to_s == INCOMING
    end

    def private_note?(message)
      message.private == true
    end

    def attachments?(message)
      message.attachments.any?
    end

    def properties_for(message, conversation)
      ConversationEventsListener.properties_for(conversation).merge(
        messageId: message.id,
        contentType: message.content_type,
        hasAttachments: attachments?(message)
      )
    end

    def enqueue(message, conversation)
      occurred_at = message.created_at || Time.zone.now
      payload = {
        userId: "crm:#{conversation.contact_id}",
        event: EVENT_NAME,
        properties: properties_for(message, conversation),
        timestamp: occurred_at.utc.iso8601,
        messageId: Ritmo::EventId.uuid_v5("#{message.id}:#{EVENT_NAME}:#{occurred_at.to_i}")
      }.compact
      Ritmo::PublishEventWorker.perform_async('track', JSON.parse(payload.to_json))
    end

    def enabled?
      ActiveModel::Type::Boolean.new.cast(ENV.fetch('RITMO_ENABLED', false))
    end

    def log_missing_message
      Rails.logger.error('[Ritmo] MessageEventsListener#message_created: message is nil')
      nil
    end

    def log_missing_conversation(message)
      Rails.logger.error("[Ritmo] MessageEventsListener#message_created: conversation missing for message #{message.id}")
      nil
    end

    def log_missing_contact(message, conversation)
      Rails.logger.debug do
        "[Ritmo] MessageEventsListener#message_created: conversation #{conversation.id} has no contact, " \
          "message #{message.id} skipped"
      end
      nil
    end

    def log_failure(handler, error)
      Rails.logger.error("[Ritmo] MessageEventsListener##{handler} failed: #{error.class}: #{error.message}")
      Sentry.capture_exception(error) if defined?(Sentry)
      nil
    end
  end
end
