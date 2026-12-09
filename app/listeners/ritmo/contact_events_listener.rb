# frozen_string_literal: true

module Ritmo
  class ContactEventsListener
    def contact_created(data)
      identify(data, :contact_created)
    end

    def contact_updated(data)
      identify(data, :contact_updated)
    end

    def contact_label_added(data)
      identify(data, :contact_label_added)
    end

    def contact_label_removed(data)
      identify(data, :contact_label_removed)
    end

    def contact_custom_attribute_changed(data)
      identify(data, :contact_custom_attribute_changed)
    end

    # rubocop:disable Metrics/CyclomaticComplexity
    def contact_deleted(data)
      return if data.respond_to?(:data)

      event = unpack(data)
      contact = event[:contact]
      contact_id = contact&.id || event[:contact_id]
      return if contact_id.blank? || !enabled?

      enqueue('delete', { userIds: ["crm:#{contact_id}"] }, "#{contact_id}:deleted:#{event[:deleted_at] || contact&.updated_at}")
    rescue StandardError => e
      log_failure(__method__, e)
    end
    # rubocop:enable Metrics/CyclomaticComplexity

    private

    # rubocop:disable Metrics/CyclomaticComplexity, Layout/FirstHashElementIndentation
    def identify(data, event_name)
      return if data.respond_to?(:data)

      event = unpack(data)
      contact = event[:contact]
      return unless contact && enabled?

      enqueue('identify', {
        userId: "crm:#{contact.id}",
        contactId: contact.id,
        messageIdSeed: "#{contact.id}:#{event_name}:#{contact.updated_at&.iso8601 || contact.created_at&.iso8601}"
      }, "#{contact.id}:#{event_name}:#{contact.updated_at&.iso8601 || contact.created_at&.iso8601}")
    rescue StandardError => e
      log_failure(__method__, e)
    end
    # rubocop:enable Metrics/CyclomaticComplexity, Layout/FirstHashElementIndentation

    def unpack(data)
      data[:data] || data
    end

    def enabled?
      ActiveModel::Type::Boolean.new.cast(ENV.fetch('RITMO_ENABLED', false))
    end

    def enqueue(kind, payload, seed)
      payload[:messageId] = uuid_v5(seed)
      Ritmo::PublishEventWorker.perform_async(kind, JSON.parse(payload.to_json))
    end

    def uuid_v5(seed)
      Ritmo::EventId.uuid_v5(seed)
    end

    def log_failure(handler, error)
      Rails.logger.error("[Ritmo] ContactEventsListener##{handler} failed: #{error.class}: #{error.message}")
      Sentry.capture_exception(error) if defined?(Sentry)
      nil
    end
  end
end
