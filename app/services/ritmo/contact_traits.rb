# frozen_string_literal: true

module Ritmo
  class ContactTraits
    # rubocop:disable Metrics/MethodLength
    def self.build(contact)
      attributes = contact.custom_attributes || {}
      name = contact.name.to_s.strip
      first_name, last_name = name.split(/\s+/, 2)
      labels = contact.label_list.to_a

      {
        crmContactId: contact.id,
        email: contact.email,
        phone: contact.phone_number,
        name: contact.name,
        firstName: first_name,
        lastName: last_name,
        identifier: contact.identifier,
        blocked: contact.blocked,
        labels: labels,
        customAttributes: attributes,
        language: attributes['language'],
        timezone: attributes['timezone'],
        city: contact.additional_attributes&.dig('city'),
        country: contact.additional_attributes&.dig('country'),
        createdAt: contact.created_at&.utc&.iso8601(0)
      }.compact.tap do |traits|
        traits[:email] = contact.email
        traits[:phone] = contact.phone_number
      end
    end
    # rubocop:enable Metrics/MethodLength
  end
end
