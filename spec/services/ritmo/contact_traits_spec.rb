# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Ritmo::ContactTraits do
  it 'maps contact fields, labels, attributes and omits nil values' do
    contact = instance_double(Contact, id: 'abc', email: nil, phone_number: '+5511', name: 'Ada Lovelace',
                                       identifier: nil, blocked: false, custom_attributes: { 'language' => 'pt-BR' },
                                       additional_attributes: { 'city' => 'São Paulo' }, created_at: Time.utc(2026, 1, 2),
                                       label_list: %w[VIP Cliente])

    traits = described_class.build(contact)
    expect(traits).to include(
      crmContactId: 'abc', phone: '+5511', name: 'Ada Lovelace', firstName: 'Ada', lastName: 'Lovelace',
      blocked: false, labels: %w[VIP Cliente], customAttributes: { 'language' => 'pt-BR' },
      language: 'pt-BR', city: 'São Paulo', createdAt: '2026-01-02T00:00:00Z'
    )
    expect(traits).not_to have_key(:email)
  end

  it 'omits lastName when the name has no space' do
    contact = instance_double(Contact, id: 'abc', email: nil, phone_number: nil, name: 'Ada', identifier: nil,
                                       blocked: true, custom_attributes: {}, additional_attributes: {},
                                       created_at: nil, label_list: [])
    expect(described_class.build(contact)).to include(firstName: 'Ada', blocked: true)
    expect(described_class.build(contact)).not_to have_key(:lastName)
  end
end
