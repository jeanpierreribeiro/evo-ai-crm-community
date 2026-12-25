# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Scheduled action retry authorization', type: :request do
  let(:user) do
    User.create!(name: 'Agent', email: "scheduled-agent-#{SecureRandom.hex(4)}@example.com").tap do |agent|
      role = Role.find_or_create_by!(key: 'agent') { |record| record.name = 'Agent' }
      UserRole.create!(user: agent, role: role)
    end
  end
  let(:contact) { Contact.create!(name: "Contact #{SecureRandom.hex(4)}") }
  let(:action) do
    ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'send_message',
                            scheduled_for: 1.hour.from_now, payload: { message: 'hello' }, status: 'failed',
                            retry_count: 3, max_retries: 3)
  end

  before do
    probe = user
    allow_any_instance_of(Api::BaseController).to receive(:authenticate_request!) do
      Current.user = probe
      Current.evo_permission_cache ||= {}
    end
  end

  after { Current.reset }

  it 'allows a regular agent to retry a failed action' do
    allow_any_instance_of(ScheduledActionPolicy).to receive(:retry?).and_call_original
    post "/api/v1/scheduled_actions/#{action.id}/retry", as: :json

    expect(response).to have_http_status(:ok)
    expect(action.reload).to have_attributes(status: 'scheduled', retry_count: 0, error_message: nil)
  end

  it 'returns 403 when the policy denies retry' do
    allow_any_instance_of(ScheduledActionPolicy).to receive(:retry?).and_return(false)
    post "/api/v1/scheduled_actions/#{action.id}/retry", as: :json

    expect(response).to have_http_status(:forbidden)
    expect(action.reload.status).to eq('failed')
  end

  it 'rejects retry unless the action is failed' do
    action.update_column(:status, 'completed')
    post "/api/v1/scheduled_actions/#{action.id}/retry", as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(action.reload.status).to eq('completed')
  end

  it 'filters actions by process run' do
    action.update_column(:process_run_id, 'run-filtered')
    other = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'send_message',
                                    scheduled_for: 1.hour.from_now, payload: { message: 'other' },
                                    process_run_id: 'another-run')
    get '/api/v1/scheduled_actions', params: { process_run_id: 'run-filtered' },
                                     headers: { 'Accept' => 'application/json' }

    expect(response).to have_http_status(:ok)
    # Compara os ids: o número solto no texto da resposta casava por acaso com datas e outros campos.
    expect(response.parsed_body['data'].pluck('id')).to eq([action.id])
    expect(other).to be_persisted
  end

  it 'lists active businesses linked directly and by conversation with pipeline visibility' do
    direct_item = make_pipeline_item(contact: contact, pipeline_active: true)
    channel = Channel::WebWidget.create!(website_url: 'https://task-targets.example.test')
    inbox = Inbox.create!(name: "Task targets #{SecureRandom.hex(4)}", channel: channel)
    contact_inbox = ContactInbox.create!(inbox: inbox, contact: contact, source_id: "targets-#{SecureRandom.hex(4)}")
    conversation = Conversation.create!(inbox: inbox, contact: contact, contact_inbox: contact_inbox)
    conversation_item = make_pipeline_item(contact: contact, conversation: conversation, pipeline_active: true)
    inactive_item = make_pipeline_item(contact: contact, pipeline_active: false)

    get '/api/v1/scheduled_actions/task_targets', params: { contact_id: contact.id },
                                                  headers: { 'Accept' => 'application/json' }

    expect(response).to have_http_status(:ok)
    expect(response.body).to include(direct_item.id, conversation_item.id)
    expect(response.body).not_to include(inactive_item.id)
  end

  it 'returns 404 when task targets use a missing contact' do
    get '/api/v1/scheduled_actions/task_targets', params: { contact_id: SecureRandom.uuid },
                                                  headers: { 'Accept' => 'application/json' }

    expect(response).to have_http_status(:not_found)
  end

  it 'updates the contact, action type and recurrence fields on an editable failure' do
    other_contact = Contact.create!(name: "Other contact #{SecureRandom.hex(4)}")
    patch "/api/v1/scheduled_actions/#{action.id}", params: {
      scheduled_action: { contact_id: other_contact.id, action_type: 'execute_webhook',
                          scheduled_for: 2.hours.from_now.iso8601, max_retries: 5,
                          recurrence_type: 'weekly', payload: { webhook_url: 'https://example.test' } }
    }, as: :json

    expect(response).to have_http_status(:ok)
    expect(action.reload).to have_attributes(contact_id: other_contact.id, action_type: 'execute_webhook',
                                             status: 'scheduled', retry_count: 0, max_retries: 5,
                                             recurrence_type: 'weekly')
  end

  %w[completed executing cancelled].each do |locked_status|
    it "rejects PATCH and DELETE when the action is #{locked_status}" do
      action.update_column(:status, locked_status)

      patch "/api/v1/scheduled_actions/#{action.id}",
            params: { scheduled_action: { payload: { message: 'changed' } } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(action.reload.status).to eq(locked_status)

      delete "/api/v1/scheduled_actions/#{action.id}", as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(action.reload.status).to eq(locked_status)
    end
  end

  it 'rejects PATCH of a failed action without a future scheduled_for' do
    patch "/api/v1/scheduled_actions/#{action.id}",
          params: { scheduled_action: { payload: { message: 'changed' } } }, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(action.reload.status).to eq('failed')
  end

  it 'ignores process execution fields in PATCH' do
    action.update_column(:process_run_id, 'original-run')
    patch "/api/v1/scheduled_actions/#{action.id}", params: {
      scheduled_action: { scheduled_for: 2.hours.from_now.iso8601, process_run_id: 'changed-run',
                          process_run_step_id: 'changed-step' }
    }, as: :json

    expect(response).to have_http_status(:ok)
    expect(action.reload).to have_attributes(process_run_id: 'original-run', process_run_step_id: nil)
  end

  def make_pipeline_item(contact:, pipeline_active:, conversation: nil)
    pipeline = Pipeline.create!(name: "Target pipeline #{SecureRandom.hex(4)}", pipeline_type: 'sales',
                                created_by: user, is_active: pipeline_active)
    stage = PipelineStage.create!(pipeline: pipeline, name: 'Lead', position: 1)
    PipelineItem.create!(pipeline: pipeline, pipeline_stage: stage,
                         contact: conversation ? nil : contact, conversation: conversation)
  end
end
