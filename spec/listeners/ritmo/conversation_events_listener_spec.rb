# frozen_string_literal: true

require 'rails_helper'
require 'sidekiq/testing'

RSpec.describe Ritmo::ConversationEventsListener do
  let(:listener) { described_class.new }
  let(:inbox) { instance_double(Inbox, channel_type: 'Channel::WebWidget') }
  let(:conversation) do
    instance_double(
      Conversation,
      id: 'conversation-1',
      inbox_id: 'inbox-1',
      inbox: inbox,
      contact_id: 'contact-1',
      status: 'open',
      assignee_id: 'user-7',
      label_list: %w[VIP Suporte],
      created_at: Time.utc(2026, 1, 1, 10, 0, 0),
      updated_at: Time.utc(2026, 1, 2, 11, 30, 0)
    )
  end

  before do
    Sidekiq::Testing.fake!
    Ritmo::PublishEventWorker.clear
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('RITMO_ENABLED', false).and_return('true')
  end

  after { Ritmo::PublishEventWorker.clear }

  def job_args
    Ritmo::PublishEventWorker.jobs.map { |job| job['args'] }
  end

  it 'does not enqueue while the integration gate is off' do
    allow(ENV).to receive(:fetch).with('RITMO_ENABLED', false).and_return('false')
    listener.conversation_created(data: { conversation: conversation })
    listener.conversation_resolved(data: { conversation: conversation })

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
  end

  it 'tracks conversation creation with lean properties and the CRM contact as user' do
    listener.conversation_created(data: { conversation: conversation })

    kind, payload = job_args.first
    expect(kind).to eq('track')
    expect(payload).to include(
      'userId' => 'crm:contact-1',
      'event' => 'CONVERSATION_CREATED',
      'timestamp' => '2026-01-01T10:00:00Z',
      'properties' => {
        'conversationId' => 'conversation-1',
        'inboxId' => 'inbox-1',
        'channel' => 'Channel::WebWidget',
        'status' => 'open',
        'assigneeId' => 'user-7',
        'labels' => %w[VIP Suporte]
      }
    )
    expect(payload['messageId']).to match(/\A[0-9a-f-]{36}\z/)
  end

  it 'tracks only the transition to resolved, timestamped by updated_at' do
    resolved = instance_double(Conversation, id: 'conversation-1', inbox_id: 'inbox-1', inbox: inbox,
                                             contact_id: 'contact-1', status: 'resolved', assignee_id: nil,
                                             label_list: [], created_at: Time.utc(2026, 1, 1, 10),
                                             updated_at: Time.utc(2026, 1, 2, 11, 30))

    listener.conversation_resolved(data: { conversation: resolved })

    _, payload = job_args.last
    expect(payload['event']).to eq('CONVERSATION_RESOLVED')
    expect(payload['timestamp']).to eq('2026-01-02T11:30:00Z')
    expect(payload['properties']).to include('status' => 'resolved')
    expect(payload['properties']).not_to have_key('assigneeId')
    expect(payload['properties']).not_to have_key('labels')
  end

  it 'does not track a status change to anything other than resolved' do
    listener.conversation_resolved(data: { conversation: conversation })

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
  end

  it 'skips conversations without a contact and logs it in debug' do
    orphan = instance_double(Conversation, id: 'conversation-2', contact_id: nil)
    logged = []
    allow(Rails.logger).to receive(:debug) { |&block| logged << block.call }

    listener.conversation_created(data: { conversation: orphan })

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
    expect(logged.join).to match(/conversation-2 has no contact/)
  end

  it 'ignores Events::Base envelopes that also reach global Wisper' do
    envelope = Events::Base.new('conversation.created', Time.zone.now, { conversation: conversation })

    listener.conversation_created(envelope)

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
  end

  it 'never sends message content, only conversation metadata' do
    listener.conversation_created(data: { conversation: conversation })

    properties = job_args.first.last['properties']
    expect(properties.keys).to contain_exactly(
      'conversationId', 'inboxId', 'channel', 'status', 'assigneeId', 'labels'
    )
  end
end
