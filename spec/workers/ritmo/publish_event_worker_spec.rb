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
