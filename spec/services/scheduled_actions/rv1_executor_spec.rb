# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ScheduledActions::ExecutorService, 'regressões RV-1' do
  self.use_transactional_tests = false
  let(:user) { User.create!(name: 'RV1', email: "rv1-#{SecureRandom.hex(8)}@example.com") }
  let(:contact) { Contact.create!(name: 'RV1 contato') }
  let(:inbox) { Inbox.create!(name: 'RV1', channel: Channel::WebWidget.create!(website_url: 'https://example.test')) }
  let(:contact_inbox) { ContactInbox.create!(contact: contact, inbox: inbox, source_id: SecureRandom.uuid) }
  let(:conversation) { Conversation.create!(contact: contact, inbox: inbox, contact_inbox: contact_inbox) }

  after do
    ids = ScheduledAction.where(created_by: user.id).select(:id)
    ScheduledActionExecutionLog.where(scheduled_action_id: ids).delete_all
    ScheduledActionNotification.where(scheduled_action_id: ids).delete_all
    ScheduledAction.where(id: ids).delete_all
    Message.where(conversation_id: Conversation.where(contact_id: contact.id).select(:id)).delete_all
    Conversation.where(contact_id: contact.id).delete_all
    ContactInbox.where(contact_id: contact.id).delete_all
    Contact.where(id: contact.id).delete_all
    User.where(id: user.id).delete_all
  end

  def action_for(type, payload, **attrs)
    action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: type,
                                     payload: payload, scheduled_for: 1.hour.from_now, **attrs)
    action.update_column(:scheduled_for, 1.minute.ago)
    action
  end

  def run(action)
    described_class.new(action).execute
  end

  it 'recusa conversa legada pertencente a outro contato, mesmo com dados antigos inválidos' do
    other = Contact.create!(name: 'Outro')
    action = action_for('send_message', { content: 'sigilo' }, conversation: conversation)
    action.update_column(:contact_id, other.id)
    expect { run(action) }.not_to change(Message, :count)
    expect(action.reload.status).to eq('failed')
  end

  %w[cancelled edited swept].each do |change|
    it "não cria mensagem quando a posse muda antes do efeito: #{change}" do
      action = action_for('send_message', { content: 'não enviar' }, conversation: conversation)
      service = described_class.new(action)
      allow(service).to receive(:execute_action).and_wrap_original do |original|
        case change
        when 'cancelled' then action.update_columns(status: 'cancelled')
        when 'edited' then action.update_columns(status: 'scheduled', execution_attempt: action.execution_attempt + 1)
        when 'swept' then action.update_columns(status: 'failed')
        end
        original.call
      end
      expect { service.execute }.not_to change(Message, :count)
    end
  end

  it 'rejeita efeito externo quando a reserva deixou de existir' do
    action = action_for('execute_webhook', { webhook_url: 'https://example.test' })
    service = described_class.new(action)
    allow(service).to receive(:execute_action).and_wrap_original do |original|
      action.update_columns(status: 'cancelled')
      original.call
    end
    expect(HTTParty).not_to receive(:post)
    service.execute
  end

  it 'recusa gravar mensagem dentro de transação externa que adiaria after_commit' do
    action = action_for('send_message', { content: 'transação externa' }, conversation: conversation)
    expect(SendReplyJob).not_to receive(:perform_later)
    expect do
      ScheduledAction.transaction { run(action) }
    end.not_to change(Message, :count)
    expect(action.reload.status).to eq('failed')
  end

  it 'não envia e-mail quando a execução foi varrida antes do efeito' do
    contact.update!(email: 'rv1@example.test')
    action = action_for('send_message', { channel: 'email', subject: 'assunto', message: 'corpo' })
    service = described_class.new(action)
    allow(service).to receive(:execute_action).and_wrap_original do |original|
      action.update_columns(status: 'failed')
      original.call
    end
    expect(ScheduledActionMailer).not_to receive(:send_email)
    service.execute
  end

  it 'não permite que uma tentativa antiga conclua uma nova tentativa varrida' do
    action = action_for('execute_webhook', { webhook_url: 'https://example.test' })
    service = described_class.new(action)
    allow(service).to receive(:execute_action).and_wrap_original do |_original|
      action.update_columns(status: 'failed', retry_count: action.max_retries,
                            execution_attempt: action.execution_attempt + 2)
      { success: true, data: {} }
    end
    service.execute
    expect(action.reload.status).to eq('failed')
  end

  it 'permite que a mesma tentativa conclua após a varredura se o efeito terminou' do
    action = action_for('execute_webhook', { webhook_url: 'https://example.test' })
    service = described_class.new(action)
    allow(service).to receive(:execute_action) do
      action.update_columns(status: 'failed', retry_count: action.max_retries,
                            error_message: 'Execução interrompida; a ação pode ter sido enviada. Confira antes de tentar de novo.')
      { success: true, data: {} }
    end
    service.execute
    expect(action.reload.status).to eq('completed')
  end

  it 'repara enfileiramento quando callback anterior a send_reply falha' do
    action = action_for('send_message', { content: 'antes' }, conversation: conversation)
    allow_any_instance_of(Message).to receive(:reopen_conversation).and_raise('callback antes')
    expect(SendReplyJob).to receive(:perform_later).once.and_call_original
    expect { run(action) }.to change(Message, :count).by(1)
    expect(action.reload.status).to eq('completed')
  end

  it 'não enfileira novamente quando callback posterior a send_reply falha' do
    action = action_for('send_message', { content: 'depois' }, conversation: conversation)
    allow_any_instance_of(Message).to receive(:execute_message_template_hooks).and_raise('callback depois')
    expect(SendReplyJob).to receive(:perform_later).once.and_call_original
    expect { run(action) }.to change(Message, :count).by(1)
    expect(action.reload.status).to eq('completed')
  end

  it 'não recria mensagem nem tenta automaticamente quando o enqueue falha' do
    action = action_for('send_message', { content: 'erro de fila' }, conversation: conversation)
    allow(SendReplyJob).to receive(:perform_later).and_raise('fila indisponível')
    expect(ScheduledActionsProcessorJob).not_to receive(:set)
    expect { run(action) }.to change(Message, :count).by(1)
    expect(action.reload).to have_attributes(status: 'failed', retry_count: action.max_retries)
  end

  it 'ignora job antigo mesmo quando retry_count volta ao mesmo valor' do
    action = action_for('execute_webhook', { webhook_url: 'https://example.test' })
    allow(HTTParty).to receive(:post).and_raise(Errno::ECONNREFUSED)
    run(action)
    old_attempt = action.reload.execution_attempt
    action.with_lock { action.update!(status: 'scheduled', retry_count: 0, execution_attempt: action.execution_attempt + 1) }
    run(action)
    expect(action.reload.retry_count).to eq(1)
    expect(HTTParty).not_to receive(:post)
    ScheduledActionsProcessorJob.perform_now(action.id, old_attempt)
    expect(action.reload.status).to eq('failed')
  end
end
