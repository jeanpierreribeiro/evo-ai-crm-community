# frozen_string_literal: true

require 'rails_helper'
require 'sidekiq/testing'

RSpec.describe Ritmo::MessageEventsListener do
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
      label_list: %w[VIP]
    )
  end
  let(:message) do
    instance_double(
      Message,
      id: 'message-1',
      message_type: 'incoming',
      private: false,
      content_type: 'text',
      content: 'meu cartão é 4111 1111 1111 1111',
      conversation: conversation,
      conversation_id: 'conversation-1',
      attachments: [],
      created_at: Time.utc(2026, 1, 3, 9, 15, 0)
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
    listener.message_created(data: { message: message })

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
  end

  it 'tracks an incoming message for the CRM contact' do
    listener.message_created(data: { message: message })

    kind, payload = job_args.first
    expect(kind).to eq('track')
    expect(payload).to include(
      'userId' => 'crm:contact-1',
      'event' => 'MESSAGE_RECEIVED',
      'timestamp' => '2026-01-03T09:15:00Z',
      'properties' => {
        'conversationId' => 'conversation-1',
        'inboxId' => 'inbox-1',
        'channel' => 'Channel::WebWidget',
        'status' => 'open',
        'assigneeId' => 'user-7',
        'labels' => %w[VIP],
        'messageId' => 'message-1',
        'contentType' => 'text',
        'hasAttachments' => false
      }
    )
    expect(payload['messageId']).to match(/\A[0-9a-f-]{36}\z/)
  end

  it 'never sends the message content' do
    listener.message_created(data: { message: message })

    payload = job_args.first.last
    expect(payload.to_json).not_to include('4111')
    expect(payload['properties']).not_to have_key('content')
  end

  it 'reports attachments presence' do
    with_attachment = instance_double(Message, id: 'message-2', message_type: 'incoming', private: false,
                                               content_type: 'image', conversation: conversation,
                                               attachments: [instance_double(Attachment)], created_at: Time.utc(2026, 1, 3))
    listener.message_created(data: { message: with_attachment })

    expect(job_args.last.last['properties']).to include('hasAttachments' => true, 'contentType' => 'image')
  end

  it 'does not track outgoing messages, private notes or activity messages' do
    outgoing = instance_double(Message, id: 'message-3', message_type: 'outgoing', private: false)
    note = instance_double(Message, id: 'message-4', message_type: 'incoming', private: true)
    activity = instance_double(Message, id: 'message-5', message_type: 'activity', private: false)

    listener.message_created(data: { message: outgoing })
    listener.message_created(data: { message: note })
    listener.message_created(data: { message: activity })

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
  end

  it 'skips messages whose conversation has no contact and logs it in debug' do
    orphan_conversation = instance_double(Conversation, id: 'conversation-2', contact_id: nil)
    orphan_message = instance_double(Message, id: 'message-6', message_type: 'incoming', private: false,
                                              conversation: orphan_conversation)
    logged = []
    allow(Rails.logger).to receive(:debug) { |&block| logged << block.call }

    listener.message_created(data: { message: orphan_message })

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
    expect(logged.join).to match(/conversation-2 has no contact.*message-6 skipped/)
  end

  it 'ignores Events::Base envelopes that also reach global Wisper' do
    envelope = Events::Base.new('message.created', Time.zone.now, { message: message })

    listener.message_created(envelope)

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
  end

  it 'tracks Ritmo message delivery status without message content' do
    tracked_message = instance_double(Message, id: 44, status: 'delivered', updated_at: Time.utc(2026, 1, 4),
      additional_attributes: { 'ritmo' => { 'message_id' => 'ritmo-1', 'workspace_id' => 'ws', 'journey_id' => nil, 'node_id' => 'n', 'template_id' => 'tpl' } },
      conversation: conversation, external_error: nil, content: 'private text')
    listener.message_updated(data: { message: tracked_message, changed_attributes: { status: ['sent', 'delivered'] } })

    payload = job_args.last.last
    expect(payload['event']).to eq('RTWhatsappDelivered')
    expect(payload['properties']).to include('messageId' => 'ritmo-1', 'workspaceId' => 'ws', 'crmMessageId' => 44,
                                               'conversationId' => 'conversation-1', 'inboxId' => 'inbox-1')
    expect(payload.to_json).not_to include('private text')
  end

  it 'preserves the broadcast id on WhatsApp status events' do
    tracked_message = instance_double(Message, id: 45, status: 'read', updated_at: Time.utc(2026, 1, 4),
      additional_attributes: { 'ritmo' => { 'message_id' => 'ritmo-2', 'workspace_id' => 'ws', 'broadcast_id' => 'broadcast-9' } },
      conversation: conversation, external_error: nil)
    listener.message_updated(data: { message: tracked_message, changed_attributes: { status: ['delivered', 'read'] } })

    expect(job_args.last.last.dig('properties', 'broadcastId')).to eq('broadcast-9')
  end

  it 'publishes bulk status publisher events through the same status listener' do
    tracked_message = instance_double(Message, id: 46, status: 'delivered', updated_at: Time.utc(2026, 1, 4),
      additional_attributes: { 'ritmo' => { 'message_id' => 'ritmo-bulk', 'workspace_id' => 'ws' } },
      conversation: conversation, external_error: nil, saved_change_to_status?: false)
    listener.message_status_changed(data: { message: tracked_message, previous_status: 'sent', status: 'delivered' })

    expect(job_args.last.last['event']).to eq('RTWhatsappDelivered')
  end

  it 'does not double publish service status changes already handled by message_updated' do
    tracked_message = instance_double(Message, id: 47, status: 'delivered', updated_at: Time.utc(2026, 1, 4),
      additional_attributes: { 'ritmo' => { 'message_id' => 'ritmo-single', 'workspace_id' => 'ws' } },
      conversation: conversation, external_error: nil, saved_change_to_status?: true)
    listener.message_status_changed(data: { message: tracked_message, previous_status: 'sent', status: 'delivered' })

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
  end
end
