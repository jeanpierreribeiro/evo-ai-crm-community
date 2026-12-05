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
