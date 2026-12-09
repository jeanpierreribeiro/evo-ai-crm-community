# frozen_string_literal: true

require 'rails_helper'
require 'sidekiq/testing'

RSpec.describe Ritmo::ContactEventsListener do
  let(:listener) { described_class.new }
  let(:contact) do
    instance_double(Contact, id: 'contact-1', name: 'Ada Lovelace', email: 'ada@example.com', phone_number: nil,
                             identifier: nil, blocked: false, custom_attributes: {}, additional_attributes: {},
                             created_at: Time.utc(2026, 1, 1), updated_at: Time.utc(2026, 1, 2), label_list: %w[VIP])
  end

  before do
    Sidekiq::Testing.fake!
    Ritmo::PublishEventWorker.clear
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('RITMO_ENABLED', false).and_return('true')
  end

  after { Ritmo::PublishEventWorker.clear }

  it 'does not enqueue while the integration gate is off' do
    allow(ENV).to receive(:fetch).with('RITMO_ENABLED', false).and_return('false')
    listener.contact_created(data: { contact: contact })
    expect(Ritmo::PublishEventWorker.jobs).to be_empty
  end

  it 'queues contact identity for create and update with distinct event IDs' do
    listener.contact_created(data: { contact: contact })
    listener.contact_updated(data: { contact: contact })
    first, second = Ritmo::PublishEventWorker.jobs.map { |job| job['args'] }
    expect(first[0]).to eq('identify')
    expect(first[1]).to include('userId' => 'crm:contact-1', 'contactId' => 'contact-1')
    expect(first[1]).not_to have_key('traits')
    expect(first[1]['messageId']).to match(/\A[0-9a-f-]{36}\z/)
    expect(first[1]['messageId']).not_to eq(second[1]['messageId'])
  end

  it 're-identifies for label and custom attribute changes' do
    listener.contact_label_added(data: { contact: contact })
    listener.contact_label_removed(data: { contact: contact })
    listener.contact_custom_attribute_changed(data: { contact: contact })
    expect(Ritmo::PublishEventWorker.jobs.size).to eq(3)
  end

  it 'queues CRM identity deletion when contact is deleted' do
    listener.contact_deleted(data: { contact: contact })
    args = Ritmo::PublishEventWorker.jobs.last['args']
    expect(args.first).to eq('delete')
    expect(args.second).to include('userIds' => ['crm:contact-1'])
  end
end
