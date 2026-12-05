# frozen_string_literal: true

require 'digest'

module Ritmo
  class ContactEventsListener
    UUID_NAMESPACE = '6ba7b810-9dad-11d1-80b4-00c04fd430c8'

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
        traits: ContactTraits.build(contact)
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
      namespace = [UUID_NAMESPACE.delete('-')].pack('H*')
      bytes = Digest::SHA1.digest(namespace + seed.to_s)[0, 16].bytes
      bytes[6] = (bytes[6] & 0x0f) | 0x50
      bytes[8] = (bytes[8] & 0x3f) | 0x80
      hex = bytes.pack('C*').unpack1('H*')
      [hex[0, 8], hex[8, 4], hex[12, 4], hex[16, 4], hex[20, 12]].join('-')
    end

    def log_failure(handler, error)
      Rails.logger.error("[Ritmo] ContactEventsListener##{handler} failed: #{error.class}: #{error.message}")
      Sentry.capture_exception(error) if defined?(Sentry)
      nil
    end
  end
end
