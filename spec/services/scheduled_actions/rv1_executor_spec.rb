# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ScheduledActions::ExecutorService, 'regressões RV-1' do
  self.use_transactional_tests = false
  let(:user) { User.create!(name: 'RV1', email: "rv1-#{SecureRandom.hex(8)}@example.com") }
  let(:contact) { Contact.create!(name: 'RV1 contato') }
  let(:inbox) { Inbox.create!(name: 'RV1', channel: Channel::WebWidget.create!(website_url: 'https://example.test')) }
  let(:contact_inbox) { ContactInbox.create!(contact: contact, inbox: inbox, source_id: SecureRandom.uuid) }
  let(:conversation) { Conversation.create!(contact: contact, inbox: inbox, contact_inbox: contact_inbox) }
  let(:task_item) do
    pipeline = Pipeline.create!(name: SecureRandom.uuid, pipeline_type: 'sales', created_by: user)
    stage = PipelineStage.create!(pipeline: pipeline, name: 'Lead', position: 1)
    PipelineItem.create!(pipeline: pipeline, pipeline_stage: stage, contact: contact)
  end

  after do
    Current.reset
    ids = ScheduledAction.where(created_by: user.id).select(:id)
    ScheduledActionExecutionLog.where(scheduled_action_id: ids).delete_all
    ScheduledActionNotification.where(scheduled_action_id: ids).delete_all
    ScheduledAction.where(id: ids).delete_all
    PipelineTask.where(pipeline_item_id: PipelineItem.where(contact_id: contact.id).select(:id)).delete_all
    StageMovement.where(pipeline_item_id: PipelineItem.where(contact_id: contact.id).select(:id)).delete_all
    PipelineItem.where(contact_id: contact.id).delete_all
    PipelineStage.where(pipeline_id: Pipeline.where(created_by: user.id).select(:id)).delete_all
    Pipeline.where(created_by: user.id).delete_all
    Message.where(conversation_id: Conversation.where(contact_id: contact.id).select(:id)).delete_all
    Conversation.where(contact_id: contact.id).delete_all
    ContactInbox.where(contact_id: contact.id).delete_all
    # Sem transação, o que sobrasse aqui derrubaria specs que contam todas as linhas.
    widgets = Channel::WebWidget.where(website_url: 'https://example.test')
    Inbox.where(channel_type: 'Channel::WebWidget', channel_id: widgets.select(:id)).delete_all
    widgets.delete_all
    Contact.where(name: ['RV1 contato', 'Outro']).delete_all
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

  class InterruptedAfterCommit < Exception; end

  %w[send_message create_task].each do |type|
    it "confirma #{type} com a ação antes de qualquer passo posterior" do
      attrs = type == 'send_message' ? { conversation: conversation } : {}
      payload = type == 'send_message' ? { content: 'mensagem' } : { task_title: 'tarefa', pipeline_item_id: task_item.id }
      action = action_for(type, payload, **attrs)
      service = described_class.new(action)
      allow(service).to receive(:with_execution_lock).and_wrap_original do |original, &block|
        original.call(&block)
        raise InterruptedAfterCommit
      end

      expect { service.execute }.to raise_error(InterruptedAfterCommit)
      expect(action.reload).to have_attributes(status: 'completed', executed_at: be_present)
      action.update_column(:updated_at, 16.minutes.ago)
      ScheduledActionsProcessorJob.perform_now
      expect(action.reload.status).to eq('completed')
      expect(type == 'send_message' ? Message.where(conversation_id: conversation.id).count : PipelineTask.where(pipeline_item_id: task_item.id).count).to eq(1)
      actor = user
      allow_any_instance_of(Api::BaseController).to receive(:authenticate_request!) do
        Current.user = actor
        Current.evo_permission_cache ||= {}
      end
      allow_any_instance_of(ScheduledActionPolicy).to receive(:retry?).and_return(true)
      session = ActionDispatch::Integration::Session.new(Rails.application)
      session.post "/api/v1/scheduled_actions/#{action.id}/retry", as: :json
      expect(session.response).to have_http_status(:unprocessable_entity)
    end
  end

  it 'repara a fila fora de transação e só depois executa as etapas de sucesso' do
    action = action_for('send_message', { content: 'reparo' }, conversation: conversation,
                        recurrence_type: 'daily', notify_user_id: user.id)
    allow_any_instance_of(Message).to receive(:reopen_conversation).and_raise('callback anterior')
    expect(SendReplyJob).to receive(:perform_later).once.and_wrap_original do |original, *args|
      expect(ScheduledAction.connection.transaction_open?).to be(false)
      expect(action.reload.status).to eq('completed')
      expect(ScheduledAction.where(created_by: user.id).count).to eq(1)
      original.call(*args)
    end
    expect(ScheduledActions::NotificationService).to receive(:notify_on_success).once
    expect { run(action) }.to change { ScheduledAction.where(created_by: user.id).count }.by(1)
    expect(action.reload.status).to eq('completed')
    expect(action.execution_logs.where(status: 'completed').count).to eq(1)
  end

  it 'falha sem nova tentativa e informa que a mensagem ficou na conversa se a fila falhar' do
    action = action_for('send_message', { content: 'fila' }, conversation: conversation, recurrence_type: 'daily')
    allow_any_instance_of(Message).to receive(:reopen_conversation).and_raise('callback anterior')
    allow(SendReplyJob).to receive(:perform_later).and_raise('fila indisponível')
    expect(ScheduledActionsProcessorJob).not_to receive(:set)
    expect(ScheduledActions::NotificationService).not_to receive(:notify_on_success)
    expect { run(action) }.not_to change { ScheduledAction.where(created_by: user.id).count }
    expect(action.reload).to have_attributes(status: 'failed', retry_count: action.max_retries)
    expect(action.error_message).to include('pode ter', 'mensagem', 'conversa')
    expect(conversation.messages.where(content: 'fila').count).to eq(1)
    expect(action.execution_logs.where(status: 'completed')).to be_empty
  end

  it 'não altera outra geração se o reparo da fila falhar depois de a tentativa mudar' do
    action = action_for('send_message', { content: 'fila antiga' }, conversation: conversation)
    allow_any_instance_of(Message).to receive(:reopen_conversation).and_raise('callback anterior')
    allow(SendReplyJob).to receive(:perform_later) do
      action.reload
      action.update_columns(status: 'scheduled', execution_attempt: action.execution_attempt + 1)
      raise 'fila indisponível'
    end
    run(action)
    expect(action.reload.status).to eq('scheduled')
    expect(action.execution_attempt).to eq(2)
  end

  %w[send_message execute_webhook create_task].each do |type|
    it "não executa #{type} quando o criador foi removido" do
      action = action_for(type, { content: 'conteúdo', webhook_url: 'https://example.test', task_title: 'tarefa' },
                          conversation: conversation)
      User.where(id: user.id).delete_all
      expect(ScheduledActionsProcessorJob).not_to receive(:set)
      expect(HTTParty).not_to receive(:post)
      expect(ScheduledActionMailer).not_to receive(:send_email)
      expect { run(action) }.not_to change { [Message.count, PipelineTask.count] }
      expect(action.reload).to have_attributes(status: 'failed', retry_count: action.max_retries)
      expect(action.error_message).to match(/criador.*(removido|não existe)/i)
    end
  end

  it 'não envia e-mail quando o criador foi removido' do
    action = action_for('send_message', { channel: 'email', subject: 'assunto', message: 'corpo' })
    User.where(id: user.id).delete_all
    expect(ScheduledActionMailer).not_to receive(:send_email)
    expect(ScheduledActionsProcessorJob).not_to receive(:set)
    run(action)
    expect(action.reload).to have_attributes(status: 'failed', retry_count: action.max_retries)
    expect(action.error_message).to match(/criador.*(removido|não existe)/i)
  end

  it 'não conclui quando a gravação da mensagem falha' do
    action = action_for('send_message', { content: 'erro' }, conversation: conversation)
    allow_any_instance_of(Message).to receive(:save!).and_raise('erro de gravação')
    expect { run(action) }.not_to change(Message, :count)
    expect(action.reload.status).to eq('failed')
    expect(action.executed_at).to be_nil
  end

  it 'não conclui quando a gravação da tarefa falha' do
    action = action_for('create_task', { task_title: 'erro', pipeline_item_id: task_item.id })
    allow_any_instance_of(PipelineTask).to receive(:save!).and_raise('erro de gravação')
    expect { run(action) }.not_to change(PipelineTask, :count)
    expect(action.reload.status).to eq('failed')
    expect(action.executed_at).to be_nil
  end

  it 'desfaz a mensagem se a conclusão na mesma transação falhar' do
    action = action_for('send_message', { content: 'rollback' }, conversation: conversation)
    allow_any_instance_of(ScheduledAction).to receive(:update_columns).and_wrap_original do |original, attrs|
      raise 'falha ao concluir' if attrs[:status] == 'completed'

      original.call(attrs)
    end
    expect { run(action) }.not_to change(Message, :count)
    expect(action.reload.status).to eq('failed')
    expect(action.executed_at).to be_nil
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

  it 'não publica outra vez quando a fila aceita a mensagem e perde a resposta' do
    action = action_for('send_message', { content: 'resposta perdida' }, conversation: conversation,
                        recurrence_type: 'daily', notify_user_id: user.id)
    adapter = SendReplyJob.queue_adapter
    allow(adapter).to receive(:enqueue).and_wrap_original do |original, job|
      result = original.call(job)
      raise IOError, 'resposta perdida' if job.is_a?(SendReplyJob)

      result
    end
    expect(SendReplyJob).to receive(:perform_later).once.and_call_original
    expect(ScheduledActions::NotificationService).to receive(:notify_on_failure).once
    expect(ScheduledActions::NotificationService).not_to receive(:notify_on_success)
    expect { run(action) }.not_to change { ScheduledAction.where(created_by: user.id).count }
    expect(action.reload).to have_attributes(status: 'failed', retry_count: action.max_retries, executed_at: nil)
    expect(action.error_message).to include('pode ter', 'conversa')
    expect(conversation.messages.where(content: 'resposta perdida').count).to eq(1)
  end

  it 'não publica novamente quando o enqueue é abortado' do
    action = action_for('send_message', { content: 'abortado' }, conversation: conversation)
    abort_enqueue = -> { throw :abort }
    SendReplyJob.set_callback(:enqueue, :before, abort_enqueue)
    expect(SendReplyJob).to receive(:perform_later).once.and_call_original
    run(action)
    expect(action.reload).to have_attributes(status: 'failed', retry_count: action.max_retries)
    expect(action.error_message).to include('pode ter')
  ensure
    SendReplyJob.skip_callback(:enqueue, :before, abort_enqueue) if abort_enqueue
  end

  it 'esgota tentativas e avisa falha quando a fila do retry está indisponível' do
    action = action_for('execute_webhook', { webhook_url: 'https://example.test' }, notify_user_id: user.id)
    allow(HTTParty).to receive(:post).and_raise(Errno::ECONNREFUSED, 'webhook recusado')
    allow(ScheduledActionsProcessorJob).to receive(:set).and_raise('Redis indisponível')
    expect(ScheduledActions::NotificationService).to receive(:notify_on_failure).once
    expect(ScheduledActions::NotificationService).not_to receive(:notify_on_retry)
    run(action)
    expect(action.reload).to have_attributes(status: 'failed', retry_count: action.max_retries)
    expect(action.error_message).to include('webhook recusado', 'Redis indisponível')
  end

  it 'esgota tentativas se o enqueue do retry é abortado' do
    action = action_for('execute_webhook', { webhook_url: 'https://example.test' }, notify_user_id: user.id)
    allow(HTTParty).to receive(:post).and_raise(Errno::ECONNREFUSED, 'webhook recusado')
    abort_enqueue = -> { throw :abort }
    ScheduledActionsProcessorJob.set_callback(:enqueue, :before, abort_enqueue)
    expect(ScheduledActions::NotificationService).to receive(:notify_on_failure).once
    run(action)
    expect(action.reload).to have_attributes(status: 'failed', retry_count: action.max_retries)
    expect(action.error_message).to include('webhook recusado', 'abortado')
  ensure
    ScheduledActionsProcessorJob.skip_callback(:enqueue, :before, abort_enqueue) if abort_enqueue
  end

  it 'não altera outra tentativa quando a fila do retry falha' do
    action = action_for('execute_webhook', { webhook_url: 'https://example.test' }, notify_user_id: user.id)
    allow(HTTParty).to receive(:post).and_raise(Errno::ECONNREFUSED)
    allow(ScheduledActionsProcessorJob).to receive(:set) do
      action.reload.update_columns(status: 'scheduled', execution_attempt: action.execution_attempt + 1, retry_count: 0)
      raise 'Redis indisponível'
    end
    expect(ScheduledActions::NotificationService).not_to receive(:notify_on_failure)
    run(action)
    expect(action.reload).to have_attributes(status: 'scheduled', execution_attempt: 2, retry_count: 0)
  end

  %i[notify_on_retry notify_on_failure].each do |notification|
    it "mantém o estado quando #{notification} levanta erro" do
      action = action_for('execute_webhook', { webhook_url: 'https://example.test' }, notify_user_id: user.id)
      action.update_column(:max_retries, 1) if notification == :notify_on_failure
      allow(HTTParty).to receive(:post).and_raise(Errno::ECONNREFUSED, 'webhook recusado')
      expect(ScheduledActions::NotificationService).to receive(notification).once.and_raise('aviso indisponível')
      service = described_class.new(action)
      expect(service).to receive(:handle_failure).once.and_call_original
      expect { service.execute }.not_to raise_error
      expect(action.reload).to have_attributes(status: 'failed', retry_count: 1)
      expect(action.error_message).to include('webhook recusado')
    end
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
