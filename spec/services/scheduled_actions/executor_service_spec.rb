# frozen_string_literal: true

require 'rails_helper'
require 'socket'

RSpec.describe ScheduledActions::ExecutorService do
  subject(:service) { described_class.new(scheduled_action) }

  let(:user) { User.create!(name: 'Scheduled executor', email: "scheduled-executor-#{SecureRandom.hex(4)}@example.com") }
  let(:contact) { Contact.create!(name: 'Scheduled contact', email: "scheduled-contact-#{SecureRandom.hex(4)}@example.com", phone_number: '+5511999999999') }
  let(:scheduled_action) do
    ScheduledAction.create!(created_by: user.id, contact: contact, scheduled_for: 1.hour.from_now,
                            action_type: 'send_message', payload: { 'channel' => 'whatsapp', 'message' => 'Oi' })
  end

  def reserved_service(action)
    action.update_column(:scheduled_for, 1.minute.ago)
    described_class.new(action).tap { |service| service.send(:reserve_execution, nil) }
  end

  describe '#channel_config' do
    it 'uses Channel::Whatsapp when available' do
      channel = Channel::Whatsapp.new(provider: 'whatsapp_cloud', phone_number: '+5511999999999')
      channel.save!(validate: false)
      inbox = Inbox.create!(name: 'WhatsApp', channel: channel)
      allow(Inbox).to receive(:find_by).with(channel_type: 'Channel::Whatsapp').and_call_original
      expect(Inbox).not_to receive(:find_by).with(channel_type: 'Channel::WhatsappCloud')

      config = service.send(:channel_config, 'whatsapp')

      expect(config[:inbox]).to eq(inbox)
      expect(config[:source_id]).to eq('5511999999999')
    end

    it 'falls back to Channel::WhatsappCloud when Channel::Whatsapp is unavailable' do
      channel = Channel::Whatsapp.new(provider: 'whatsapp_cloud', phone_number: '+5511888888888')
      channel.save!(validate: false)
      inbox = Inbox.create!(name: 'WhatsApp Cloud', channel: channel)
      allow(Inbox).to receive(:find_by).with(channel_type: 'Channel::Whatsapp').and_return(nil)
      allow(Inbox).to receive(:find_by).with(channel_type: 'Channel::WhatsappCloud').and_return(inbox)

      config = service.send(:channel_config, 'whatsapp')

      expect(config[:inbox]).to eq(inbox)
      expect(config[:source_id]).to eq('5511999999999')
    end

    it 'returns a not configured error when no WhatsApp inbox exists' do
      config = service.send(:channel_config, 'whatsapp')

      expect(config).to eq(
        success: false,
        error: 'WhatsApp not configured for this account'
      )
    end

    it 'resolves sms channel config with Channel::Sms inbox and phone source id' do
      inbox = Inbox.create!(name: 'SMS', channel: Channel::Sms.create!(phone_number: '+5511777777777'))

      config = service.send(:channel_config, 'sms')

      expect(config[:inbox]).to eq(inbox)
      expect(config[:source_id]).to eq('+5511999999999')
      expect(config[:error_msg]).to eq('SMS not configured for this account')
    end

    it 'resolves telegram channel config with existing contact inbox source id' do
      Channel::Telegram.insert_all!([{ id: SecureRandom.uuid, bot_token: "token-#{SecureRandom.hex(4)}", created_at: Time.current, updated_at: Time.current }])
      inbox = Inbox.create!(name: 'Telegram', channel: Channel::Telegram.last)
      ContactInbox.create!(inbox: inbox, contact: contact, source_id: 'telegram-source-id')

      config = service.send(:channel_config, 'telegram')

      expect(config[:inbox]).to eq(inbox)
      expect(config[:source_id]).to eq('telegram-source-id')
      expect(config[:error_msg]).to eq('Telegram not configured for this account')
    end

    it 'returns an explicit error for unknown channel values' do
      config = service.send(:channel_config, 'unknown')

      expect(config).to eq(
        success: false,
        error: 'Unknown channel: unknown'
      )
    end
  end

  describe 'email delivery' do
    it 'uses deliver_now and propagates SMTP errors into a failed action' do
      user = User.create!(name: 'Email executor', email: "email-executor-#{SecureRandom.hex(4)}@example.com")
      contact = Contact.create!(name: 'Email recipient', email: "recipient-#{SecureRandom.hex(4)}@example.com")
      action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'send_message',
                                       scheduled_for: 1.hour.from_now,
                                       payload: { channel: 'email', subject: 'Hello', message: 'Body' })
      action.update_column(:scheduled_for, 1.minute.ago)

      allow_any_instance_of(ActionMailer::MessageDelivery).to receive(:deliver_now).and_raise(Net::SMTPSyntaxError.new('bad SMTP syntax'))
      expect(described_class.new(action).execute).to be(false)
      expect(action.reload.status).to eq('failed')
      expect(action.error_message).to include('bad SMTP syntax')
    end

    it 'does not automatically retry an SMTP read timeout' do
      user = User.create!(name: 'SMTP timeout executor', email: "smtp-timeout-#{SecureRandom.hex(4)}@example.com")
      contact = Contact.create!(name: 'SMTP timeout recipient', email: "smtp-recipient-#{SecureRandom.hex(4)}@example.com")
      action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'send_message',
                                       scheduled_for: 1.hour.from_now, max_retries: 3,
                                       payload: { channel: 'email', subject: 'Hello', message: 'Body' })
      action.update_column(:scheduled_for, 1.minute.ago)
      allow_any_instance_of(ActionMailer::MessageDelivery).to receive(:deliver_now).and_raise(Net::ReadTimeout.new('SMTP response timeout'))
      expect(ScheduledActionsProcessorJob).not_to receive(:set)

      described_class.new(action).execute

      expect(action.reload).to have_attributes(status: 'failed', retry_count: 3)
      expect(action.error_message).to include('a entrega pode ter ocorrido')
    end
  end

  describe 'webhook payload compatibility' do
    it 'honors webhook_method case-insensitively and sends GET without a body' do
      action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'execute_webhook',
                                       scheduled_for: 1.hour.from_now,
                                       payload: { webhook_url: 'https://example.test', webhook_method: 'gEt', data: { q: 1 } })
      response = Struct.new(:success?, :code, :body).new(true, 200, '')
      expect(HTTParty).to receive(:get).with('https://example.test', hash_excluding(:body)).and_return(response)

      expect(reserved_service(action).send(:execute_webhook)[:success]).to be(true)
    end

    it 'rejects unsupported webhook methods before making a request' do
      action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'execute_webhook',
                                       scheduled_for: 1.hour.from_now,
                                       payload: { webhook_url: 'https://example.test', method: 'PATCH' })
      expect(HTTParty).not_to receive(:patch)

      expect(described_class.new(action).send(:execute_webhook)[:error]).to include('Unsupported webhook method')
    end

    it 'does not retry a GET after the local server accepts and closes the connection' do
      server = TCPServer.new('127.0.0.1', 0)
      port = server.addr[1]
      accepted = Queue.new
      acceptor = Thread.new do
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
        loop do
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break if remaining <= 0 || !IO.select([server], nil, nil, remaining)

          socket = server.accept
          accepted << true
          socket.close
        end
      ensure
        server.close unless server.closed?
      end
      WebMock.disable_net_connect!(allow: "127.0.0.1:#{port}") if defined?(WebMock)
      action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'execute_webhook',
                                       scheduled_for: 1.hour.from_now,
                                       payload: { webhook_url: "http://127.0.0.1:#{port}/", webhook_method: 'GET' })

      reserved_service(action).send(:execute_webhook)
      acceptor.join

      expect(accepted.size).to eq(1)
    ensure
      server&.close unless server&.closed?
      acceptor&.kill if acceptor&.alive?
      WebMock.disable_net_connect! if defined?(WebMock)
    end
  end

  describe 'uncertain webhook outcomes' do
    it 'treats SMTP server busy as a clear retryable response' do
      expect(service.send(:uncertain_delivery_error?, Net::SMTPServerBusy.new('421 server busy'))).to be(false)
    end

    [Net::ReadTimeout.new('read'), Net::WriteTimeout.new('write'), EOFError.new('eof'),
     IOError.new('io'), Errno::ECONNRESET.new, Errno::EPIPE.new].each do |failure|
      it "does not automatically retry after #{failure.class}" do
        action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'execute_webhook',
                                         scheduled_for: 1.hour.from_now, payload: { webhook_url: 'http://example.test' },
                                         max_retries: 3)
        action.update_column(:scheduled_for, 1.minute.ago)
        allow(HTTParty).to receive(:post).and_raise(failure)
        expect(ScheduledActionsProcessorJob).not_to receive(:set)

        described_class.new(action).execute

        expect(action.reload).to have_attributes(status: 'failed', retry_count: 3)
        expect(action.error_message).to include('a entrega pode ter ocorrido')
      end
    end

    it 'keeps connection refusal automatically retryable' do
      action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'execute_webhook',
                                       scheduled_for: 1.hour.from_now, payload: { webhook_url: 'http://example.test' },
                                       max_retries: 3)
      action.update_column(:scheduled_for, 1.minute.ago)
      allow(HTTParty).to receive(:post).and_raise(Errno::ECONNREFUSED)

      described_class.new(action).execute

      expect(action.reload).to have_attributes(status: 'failed', retry_count: 1)
    end

    it 'keeps a connection open timeout automatically retryable' do
      action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'execute_webhook',
                                       scheduled_for: 1.hour.from_now, payload: { webhook_url: 'http://example.test' },
                                       max_retries: 3)
      action.update_column(:scheduled_for, 1.minute.ago)
      allow(HTTParty).to receive(:post).and_raise(Net::OpenTimeout.new('open timeout'))

      described_class.new(action).execute

      expect(action.reload).to have_attributes(status: 'failed', retry_count: 1)
    end
  end

  # Execução varrida após 15 minutos e tentada de novo pela pessoa: quem voltou tarde não pode
  # derrubar a tentativa nova, senão a nova tentativa automática enviaria outra vez.
  it 'does not fail or requeue the newer attempt when a late execution returns an error' do
    action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'execute_webhook',
                                     scheduled_for: 1.hour.from_now, payload: { webhook_url: 'http://example.test' },
                                     max_retries: 3)
    action.update_column(:scheduled_for, 1.minute.ago)
    late = described_class.new(action)
    allow(late).to receive(:execute_action) do
      ScheduledAction.where(id: action.id).update_all(status: 'executing', execution_attempt: action.execution_attempt + 1)
      { success: false, error: 'late failure' }
    end
    expect(ScheduledActionsProcessorJob).not_to receive(:set)

    expect(late.execute).to be(false)
    expect(action.reload).to have_attributes(status: 'executing', retry_count: 0, error_message: nil)
  end

  it 'accepts legacy content when the channel key is absent' do
    inbox = Inbox.create!(name: 'Legacy message inbox', channel: Channel::WebWidget.create!(website_url: 'https://legacy.example.test'))
    contact_inbox = ContactInbox.create!(inbox: inbox, contact: contact, source_id: "legacy-#{SecureRandom.hex(4)}")
    conversation = Conversation.create!(inbox: inbox, contact: contact, contact_inbox: contact_inbox)
    action = ScheduledAction.create!(created_by: user.id, contact: contact, conversation: conversation,
                                     action_type: 'send_message', scheduled_for: 1.hour.from_now,
                                     payload: { content: 'Legacy body' })

    expect(reserved_service(action).send(:execute_send_message)[:success]).to be(true)
    expect(conversation.messages.order(:created_at).last.content).to eq('Legacy body')
  end

  describe 'message persistence after errors' do
    def conversation_for(contact)
      inbox = Inbox.create!(name: "Message inbox #{SecureRandom.hex(4)}",
                            channel: Channel::WebWidget.create!(website_url: 'https://messages.example.test'))
      contact_inbox = ContactInbox.create!(inbox: inbox, contact: contact, source_id: "msg-#{SecureRandom.hex(4)}")
      Conversation.create!(inbox: inbox, contact: contact, contact_inbox: contact_inbox)
    end

    it 'completes after a committed message raises and the reply job is enqueued once' do
      conversation = conversation_for(contact)
      action = ScheduledAction.create!(created_by: user.id, contact: contact, conversation: conversation,
                                       action_type: 'send_message', scheduled_for: 1.hour.from_now,
                                       payload: { content: 'Single delivery' })
      action.update_column(:scheduled_for, 1.minute.ago)
      service = described_class.new(action)
      lock_calls = 0
      allow(service).to receive(:with_execution_lock).and_wrap_original do |original, &block|
        result = original.call(&block)
        lock_calls += 1
        raise 'after commit callback failed' if lock_calls == 1

        result
      end
      expect(SendReplyJob).to receive(:perform_later).once.and_call_original

      service.execute

      expect(action.reload.status).to eq('completed')
      expect(conversation.messages.where(content: 'Single delivery').count).to eq(1)
    end

    it 'does not treat a different identical message as this action delivered' do
      conversation = conversation_for(contact)
      conversation.messages.create!(content: 'Same body', message_type: :outgoing, sender: user, inbox: conversation.inbox)
      action = ScheduledAction.create!(created_by: user.id, contact: contact, conversation: conversation,
                                       action_type: 'send_message', scheduled_for: 1.hour.from_now,
                                       payload: { content: 'Same body' })
      action.update_column(:scheduled_for, 1.minute.ago)
      allow_any_instance_of(Message).to receive(:save!).and_raise('save failed')

      described_class.new(action).execute

      expect(action.reload).to have_attributes(status: 'failed', retry_count: 1)
      expect(conversation.messages.where(content: 'Same body').count).to eq(1)
    end
  end

  describe 'notifications' do
    it 'calls success notification with the scheduled action only' do
      action = ScheduledAction.create!(created_by: user.id, contact: contact, notify_user_id: user.id,
                                       action_type: 'execute_webhook', scheduled_for: 1.hour.from_now,
                                       payload: { webhook_url: 'https://example.test' })
      action.update_column(:scheduled_for, 1.minute.ago)
      service = described_class.new(action)
      allow(service).to receive(:execute_action).and_return(success: true, data: {})
      expect(ScheduledActions::NotificationService).to receive(:notify_on_success).with(action)

      expect(service.execute).to be(true)
    end

    it 'calls retry notification for a retry that was scheduled' do
      action = ScheduledAction.create!(created_by: user.id, contact: contact, notify_user_id: user.id,
                                       action_type: 'execute_webhook', scheduled_for: 1.hour.from_now,
                                       payload: { webhook_url: 'https://example.test' }, max_retries: 3)
      action.update_column(:scheduled_for, 1.minute.ago)
      service = described_class.new(action)
      allow(service).to receive(:execute_action).and_return(success: false, error: 'temporary')
      expect(ScheduledActions::NotificationService).to receive(:notify_on_retry).with(action)

      expect(service.execute).to be(false)
    end

    it 'calls failure notification with the error after the final attempt' do
      action = ScheduledAction.create!(created_by: user.id, contact: contact, notify_user_id: user.id,
                                       action_type: 'execute_webhook', scheduled_for: 1.hour.from_now,
                                       payload: { webhook_url: 'https://example.test' }, max_retries: 1)
      action.update_column(:scheduled_for, 1.minute.ago)
      service = described_class.new(action)
      allow(service).to receive(:execute_action).and_return(success: false, error: 'permanent')
      expect(ScheduledActions::NotificationService).to receive(:notify_on_failure).with(action, 'permanent')

      expect(service.execute).to be(false)
    end
  end

  it 'does not create a recurrence or notify when a late executor cannot complete its reservation' do
    action = ScheduledAction.create!(created_by: user.id, contact: contact, notify_user_id: user.id,
                                     action_type: 'execute_webhook', scheduled_for: 1.hour.from_now,
                                     payload: { webhook_url: 'https://example.test' }, recurrence_type: 'daily')
    action.update_column(:scheduled_for, 1.minute.ago)
    service = described_class.new(action)
    allow(service).to receive(:execute_action) do
      ScheduledAction.where(id: action.id).update_all(status: 'scheduled')
      { success: true, data: {} }
    end
    expect(service).not_to receive(:create_next_occurrence_if_recurring)
    expect(ScheduledActions::NotificationService).not_to receive(:notify_on_success)

    expect(service.execute).to be(true)
    expect(action.reload.status).to eq('scheduled')
  end

  it 'still notifies success when creating the next occurrence fails' do
    action = ScheduledAction.create!(created_by: user.id, contact: contact, notify_user_id: user.id,
                                     action_type: 'execute_webhook', scheduled_for: 1.hour.from_now,
                                     payload: { webhook_url: 'https://example.test' }, recurrence_type: 'daily')
    action.update_column(:scheduled_for, 1.minute.ago)
    service = described_class.new(action)
    allow(service).to receive(:execute_action).and_return(success: true, data: {})
    allow(service).to receive(:create_next_occurrence_if_recurring).and_raise('next occurrence failed')
    expect(ScheduledActions::NotificationService).to receive(:notify_on_success).with(action)

    expect(service.execute).to be(true)
    expect(action.reload.status).to eq('completed')
  end
end
