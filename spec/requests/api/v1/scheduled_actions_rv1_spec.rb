# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Scheduled actions RV-1', type: :request do
  let(:user) do
    User.create!(name: 'RV1 Agent', email: "agent-rv1-#{SecureRandom.hex(8)}@example.com").tap do |u|
      role = Role.find_or_create_by!(key: 'agent') { |r| r.name = 'Agent' }
      UserRole.create!(user: u, role: role)
    end
  end
  let(:contact) { Contact.create!(name: 'Primeiro') }
  let(:other) { Contact.create!(name: 'Segundo') }
  let(:conversation) do
    inbox = Inbox.create!(name: 'RV1', channel: Channel::WebWidget.create!(website_url: 'https://example.test'))
    ci = ContactInbox.create!(contact: contact, inbox: inbox, source_id: SecureRandom.uuid)
    Conversation.create!(contact: contact, inbox: inbox, contact_inbox: ci)
  end
  before do
    actor = user
    allow_any_instance_of(Api::BaseController).to receive(:authenticate_request!) do
      Current.user = actor
      Current.evo_permission_cache ||= {}
    end
  end
  after { Current.reset }

  it 'recusa criar ação com conversa de outro contato' do
    post '/api/v1/scheduled_actions', params: { scheduled_action: { contact_id: other.id,
      conversation_id: conversation.id, action_type: 'send_message', payload: { content: 'x' },
      scheduled_for: 1.hour.from_now.iso8601 } }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it 'limpa conversa ao alterar contato e incrementa geração' do
    action = ScheduledAction.create!(created_by: user.id, contact: contact, conversation: conversation,
                                     action_type: 'send_message', payload: { content: 'x' }, scheduled_for: 1.hour.from_now)
    patch "/api/v1/scheduled_actions/#{action.id}", params: { scheduled_action: { contact_id: other.id } }, as: :json
    expect(response).to have_http_status(:ok)
    expect(action.reload).to have_attributes(contact_id: other.id, conversation_id: nil, execution_attempt: 1)
  end

  it 'recusa editar ação antiga cuja conversa não pertence ao contato' do
    action = ScheduledAction.create!(created_by: user.id, contact: contact, conversation: conversation,
                                     action_type: 'send_message', payload: { content: 'x' }, scheduled_for: 1.hour.from_now)
    action.update_column(:contact_id, other.id)
    patch "/api/v1/scheduled_actions/#{action.id}", params: { scheduled_action: { payload: { content: 'y' } } }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(action.reload.payload['content']).to eq('x')
  end

  it 'não executa job antigo após retry manual e nova falha com o mesmo retry_count' do
    action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'execute_webhook',
                                     payload: { webhook_url: 'https://example.test' }, scheduled_for: 1.hour.from_now)
    action.update_column(:scheduled_for, 1.minute.ago)
    allow(HTTParty).to receive(:post).and_raise(Errno::ECONNREFUSED)
    ScheduledActionsProcessorJob.perform_now(action.id)
    old_attempt = action.reload.execution_attempt
    expect(action.retry_count).to eq(1)
    post "/api/v1/scheduled_actions/#{action.id}/retry", as: :json
    expect(response).to have_http_status(:ok)
    ScheduledActionsProcessorJob.perform_now(action.id)
    expect(action.reload).to have_attributes(status: 'failed', retry_count: 1)
    expect(HTTParty).not_to receive(:post)
    ScheduledActionsProcessorJob.perform_now(action.id, old_attempt)
    expect(action.reload.status).to eq('failed')
  end

  it 'recusa criar e editar tarefa com negócio em funil privado de outra pessoa' do
    owner = User.create!(name: 'Owner', email: "owner-rv1-#{SecureRandom.hex(8)}@example.com")
    pipeline = Pipeline.create!(name: SecureRandom.uuid, pipeline_type: 'sales', created_by: owner, visibility: :private)
    stage = PipelineStage.create!(pipeline: pipeline, name: 'Lead', position: 1)
    item = PipelineItem.create!(pipeline: pipeline, pipeline_stage: stage, contact: contact)
    attrs = { contact_id: contact.id, action_type: 'create_task', scheduled_for: 1.hour.from_now.iso8601,
              payload: { task_title: 'x', pipeline_item_id: item.id } }
    post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'execute_webhook',
                                     payload: { webhook_url: 'https://example.test' }, scheduled_for: 1.hour.from_now)
    patch "/api/v1/scheduled_actions/#{action.id}", params: { scheduled_action: attrs }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
  end
end
