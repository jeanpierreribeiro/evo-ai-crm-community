# frozen_string_literal: true

require 'digest'

module Ritmo
  class PublishEventWorker
    include Sidekiq::Worker
    sidekiq_options queue: :integrations, retry: 5

    PII_KEYS = %w[traits properties].freeze

    def self.sanitize_payload(payload)
      return payload unless payload.is_a?(Hash)

      payload.each_with_object({}) do |(key, value), safe|
        safe[key] = PII_KEYS.include?(key.to_s) ? '[redacted]' : value
      end
    end

    sidekiq_retries_exhausted do |job, error|
      args = job['args'] || []
      payload = Ritmo::PublishEventWorker.sanitize_payload(args[1])
      job['args'][1] = payload if job['args']
      Rails.logger.error("[Ritmo] terminal failure kind=#{args[0]} error=#{error.class}")
    end

    # rubocop:disable Metrics/CyclomaticComplexity, Metrics/MethodLength
    def perform(kind, payload)
      raise ArgumentError, "unsupported Rítmo event kind: #{kind}" unless %w[identify track group delete].include?(kind)

      client = Ritmo::Client.new
      case kind
      when 'identify' then publish_identify(client, payload)
      when 'track' then client.track(payload)
      when 'group' then client.group(payload)
      when 'delete' then client.delete_users(payload.fetch('userIds'))
      end
    rescue Ritmo::Client::ConfigurationError => e
      Rails.logger.error("[Ritmo] dropped configuration error kind=#{kind}: #{e.message}")
      nil
    rescue Ritmo::Client::HTTPError => e
      if e.retryable
        Rails.logger.warn("[Ritmo] publish failed (will retry) kind=#{kind} code=#{e.code || 'network'}")
        raise
      end

      Rails.logger.error("[Ritmo] publish dropped kind=#{kind} code=#{e.code}")
      nil
    rescue StandardError => e
      Rails.logger.warn("[Ritmo] publish errored (will retry) kind=#{kind} error=#{e.class}")
      raise
    end
    # rubocop:enable Metrics/CyclomaticComplexity, Metrics/MethodLength

    private

    def publish_identify(client, payload)
      contact_id = payload['contactId'] || payload[:contactId]
      return client.identify(payload) if contact_id.blank?

      contact = Contact.find_by(id: contact_id)
      return unless contact

      traits = Ritmo::ContactTraits.build(contact).deep_stringify_keys
      seed = payload['messageIdSeed'] || payload[:messageIdSeed]
      identify_payload = payload.except('contactId', :contactId, 'messageIdSeed', :messageIdSeed)
      identify_payload['traits'] = traits
      identify_payload['timestamp'] = Time.current.iso8601(3)
      digest = Digest::SHA256.hexdigest(traits.to_json)
      identify_payload['messageId'] = Ritmo::EventId.uuid_v5("#{seed}:#{digest}")
      client.identify(identify_payload)
    end
  end
end
