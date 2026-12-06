# frozen_string_literal: true

module Ritmo
  # Conversa criada e conversa resolvida viram `track` no Rítmo (decisão D8),
  # sempre com `userId = "crm:<contact_id>"`.
  #
  # Só a transição para `resolved` envia `CONVERSATION_RESOLVED`: o model publica
  # `:conversation_resolved` apenas quando `saved_change_to_status?` e o status
  # novo é `resolved` (app/models/conversation.rb#publish_conversation_resolved).
  # A guarda de status repete a checagem para o caso de uma publicação manual
  # fora desse caminho, como no listener do Flow.
  #
  # As propriedades são enxutas e sem conteúdo de mensagem (PII): identificadores,
  # canal, status, responsável e nomes das etiquetas da conversa.
  #
  # Gate, worker e formato do evento são os mesmos da C2 (`RITMO_ENABLED`,
  # `Ritmo::PublishEventWorker` e `Ritmo::EventId`).
  class ConversationEventsListener
    def conversation_created(data)
      track(data, :conversation_created, 'CONVERSATION_CREATED')
    end

    def conversation_resolved(data)
      track(data, :conversation_resolved, 'CONVERSATION_RESOLVED')
    end

    # Propriedades da conversa, reaproveitadas pelo listener de mensagem.
    def self.properties_for(conversation)
      labels = Array(conversation.label_list).map(&:to_s).reject(&:blank?)
      properties = {
        conversationId: conversation.id,
        inboxId: conversation.inbox_id,
        channel: conversation.inbox&.channel_type,
        status: conversation.status,
        assigneeId: conversation.assignee_id
      }.compact
      properties[:labels] = labels if labels.any?
      properties
    end

    private

    def track(data, event, ritmo_event)
      return if data.respond_to?(:data)

      conversation = unpack(data)[:conversation]
      return log_missing_conversation(event) unless conversation
      return unless enabled?
      return unless trackable?(conversation, event)

      contact_id = conversation.contact_id
      return log_missing_contact(event, conversation) if contact_id.blank?

      occurred_at = occurred_at_for(conversation, event)
      enqueue(ritmo_event, contact_id, self.class.properties_for(conversation), occurred_at)
    rescue StandardError => e
      log_failure(__method__, e)
    end

    def unpack(data)
      data[:data] || data
    end

    def trackable?(conversation, event)
      event == :conversation_created || resolved?(conversation)
    end

    def resolved?(conversation)
      conversation.status.to_s == 'resolved'
    end

    def occurred_at_for(conversation, event)
      return conversation.created_at if event == :conversation_created

      conversation.updated_at || Time.zone.now
    end

    def enqueue(ritmo_event, contact_id, properties, occurred_at)
      payload = {
        userId: "crm:#{contact_id}",
        event: ritmo_event,
        properties: properties,
        timestamp: occurred_at&.utc&.iso8601,
        messageId: Ritmo::EventId.uuid_v5("#{properties[:conversationId]}:#{ritmo_event}:#{occurred_at&.to_i}")
      }.compact
      Ritmo::PublishEventWorker.perform_async('track', JSON.parse(payload.to_json))
    end

    def enabled?
      ActiveModel::Type::Boolean.new.cast(ENV.fetch('RITMO_ENABLED', false))
    end

    def log_missing_conversation(event)
      Rails.logger.error("[Ritmo] ConversationEventsListener##{event}: conversation is nil")
      nil
    end

    def log_missing_contact(event, conversation)
      Rails.logger.debug do
        "[Ritmo] ConversationEventsListener##{event}: conversation #{conversation.id} has no contact, skipped"
      end
      nil
    end

    def log_failure(handler, error)
      Rails.logger.error("[Ritmo] ConversationEventsListener##{handler} failed: #{error.class}: #{error.message}")
      Sentry.capture_exception(error) if defined?(Sentry)
      nil
    end
  end
end
