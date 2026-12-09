# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Ritmo::PublishEventWorker do
  it 're-raises retryable server errors and drops client errors' do
    client = instance_double(Ritmo::Client)
    allow(Ritmo::Client).to receive(:new).and_return(client)
    allow(client).to receive(:identify).and_raise(Ritmo::Client::HTTPError.new('server', code: 503, retryable: true))
    expect { described_class.new.perform('identify', {}) }.to raise_error(Ritmo::Client::HTTPError)

    allow(client).to receive(:identify).and_raise(Ritmo::Client::HTTPError.new('bad request', code: 400, retryable: false))
    expect(described_class.new.perform('identify', {})).to be_nil
  end

  it 'forwards legacy identify jobs with ready traits unchanged' do
    client = instance_double(Ritmo::Client)
    allow(Ritmo::Client).to receive(:new).and_return(client)
    payload = { 'userId' => 'crm:legacy', 'traits' => { 'labels' => ['legacy'] }, 'messageId' => 'old-id' }
    expect(client).to receive(:identify).with(payload)

    described_class.new.perform('identify', payload)
  end

  it 'builds identify from the current database state and includes a timestamp' do
    contact = Contact.create!(name: 'Ada Lovelace', email: 'ada-worker@example.com', type: 'person')
    stale_contact = contact.dup
    contact.update!(label_list: ['e3f4-teste'])
    client = instance_double(Ritmo::Client)
    allow(Ritmo::Client).to receive(:new).and_return(client)
    expect(client).to receive(:identify).with(hash_including(
      'userId' => "crm:#{contact.id}", 'traits' => hash_including('labels' => ['e3f4-teste']),
      'timestamp' => be_a(String), 'messageId' => match(/\A[0-9a-f-]{36}\z/)
    ))

    described_class.new.perform('identify', {
      'userId' => "crm:#{contact.id}", 'contactId' => contact.id,
      'messageIdSeed' => "#{contact.id}:contact_updated:#{stale_contact.updated_at&.iso8601}"
    })
  end

  it 'does not send identify for a deleted contact' do
    client = instance_double(Ritmo::Client)
    allow(Ritmo::Client).to receive(:new).and_return(client)
    expect(client).not_to receive(:identify)
    described_class.new.perform('identify', 'contactId' => SecureRandom.uuid, 'messageIdSeed' => 'seed')
  end

  it 'generates different message IDs when traits change' do
    contact = Contact.create!(name: 'Grace Hopper', type: 'person')
    client = instance_double(Ritmo::Client)
    allow(Ritmo::Client).to receive(:new).and_return(client)
    message_ids = []
    allow(client).to receive(:identify) { |payload| message_ids << payload['messageId'] }
    payload = { 'userId' => "crm:#{contact.id}", 'contactId' => contact.id, 'messageIdSeed' => 'same-event' }

    described_class.new.perform('identify', payload)
    contact.update!(label_list: ['vip'])
    described_class.new.perform('identify', payload)

    expect(message_ids.uniq.size).to eq(2)
  end

  it 'forwards group events to the client' do
    client = instance_double(Ritmo::Client)
    allow(Ritmo::Client).to receive(:new).and_return(client)
    payload = { 'groupId' => 'crm-company:9', 'userId' => 'crm:1', 'assigned' => true }
    expect(client).to receive(:group).with(payload)

    described_class.new.perform('group', payload)
  end

  it 'rejects unknown kinds' do
    expect { described_class.new.perform('unknown', {}) }.to raise_error(ArgumentError, /unsupported Rítmo event kind/)
  end

  it 'ignores delete when the admin key is missing' do
    client = instance_double(Ritmo::Client)
    allow(Ritmo::Client).to receive(:new).and_return(client)
    allow(client).to receive(:delete_users).and_return(nil)
    expect(described_class.new.perform('delete', { 'userIds' => ['crm:1'] })).to be_nil
  end

  it 'redacts traits from terminal Sidekiq args' do
    expect(described_class.sanitize_payload('traits' => { 'email' => 'a@b.test' }))
      .to eq('traits' => '[redacted]')
  end
end
