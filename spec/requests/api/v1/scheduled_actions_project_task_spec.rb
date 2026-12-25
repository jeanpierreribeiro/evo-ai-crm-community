# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Scheduled actions linked to project tasks', type: :request do
  let(:user) do
    User.create!(name: 'Project task action owner', email: "project-task-#{SecureRandom.hex(8)}@example.com").tap do |u|
      role = Role.find_or_create_by!(key: 'agent') { |r| r.name = 'Agent' }
      UserRole.create!(user: u, role: role)
    end
  end
  let(:contact) { Contact.create!(name: 'Project task action contact') }
  let(:base_attrs) do
    { contact_id: contact.id, action_type: 'execute_webhook', scheduled_for: 1.hour.from_now.iso8601,
      payload: { webhook_url: 'https://example.test' } }
  end
  let(:task_link) do
    { project_task_id: 'task-42', project_task_column_id: 'column-3', project_task_column_name: 'Em andamento' }
  end

  before do
    actor = user
    allow_any_instance_of(Api::BaseController).to receive(:authenticate_request!) do
      Current.user = actor
      Current.evo_permission_cache ||= {}
    end
  end
  after { Current.reset }

  def create_action(attrs, headers: {})
    post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, headers: headers, as: :json
  end

  it 'cria e serializa o vínculo com tarefa' do
    create_action(base_attrs.merge(task_link))

    expect(response).to have_http_status(:created)
    expect(response.parsed_body['data']).to include(
      'project_task_id' => 'task-42',
      'project_task_column_id' => 'column-3',
      'project_task_column_name' => 'Em andamento'
    )
  end

  it 'filtra por tarefa sem misturar ações de execução' do
    create_action(base_attrs.merge(task_link))
    task_action_id = response.parsed_body.dig('data', 'id')
    create_action(base_attrs)
    create_action(base_attrs.merge(task_link, project_task_id: 'another-task'))
    create_action(base_attrs.merge(process_run_id: 'run-42', process_run_step_id: 'step-2'))

    get '/api/v1/scheduled_actions', params: { project_task_id: 'task-42' },
                                     headers: { 'Accept' => 'application/json' }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch('data').map { |item| item.fetch('id') }).to eq([task_action_id])
  end

  it 'aceita o filtro de tarefa com espaços ao redor do texto' do
    create_action(base_attrs.merge(task_link))

    get '/api/v1/scheduled_actions', params: { project_task_id: '  task-42  ' },
                                     headers: { 'Accept' => 'application/json' }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch('data').map { |item| item.fetch('project_task_id') }).to eq(['task-42'])
  end

  it 'mantém a listagem sem filtro quando project_task_id não é enviado' do
    create_action(base_attrs.merge(task_link))
    create_action(base_attrs.merge(task_link, project_task_id: 'another-task'))

    get '/api/v1/scheduled_actions', headers: { 'Accept' => 'application/json' }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch('data').map { |item| item.fetch('project_task_id') })
      .to contain_exactly('task-42', 'another-task')
  end

  it 'rejeita project_task_id vazio' do
    get '/api/v1/scheduled_actions', params: { project_task_id: '' },
                                     headers: { 'Accept' => 'application/json' }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig('error', 'code')).to eq(ApiErrorCodes::VALIDATION_ERROR)
  end

  it 'rejeita project_task_id com apenas espaços' do
    get '/api/v1/scheduled_actions', params: { project_task_id: '   ' },
                                     headers: { 'Accept' => 'application/json' }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig('error', 'code')).to eq(ApiErrorCodes::VALIDATION_ERROR)
  end

  it 'rejeita project_task_id em lista' do
    get '/api/v1/scheduled_actions', params: { project_task_id: ['task-42', 'another-task'] },
                                     headers: { 'Accept' => 'application/json' }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig('error', 'code')).to eq(ApiErrorCodes::VALIDATION_ERROR)
  end

  it 'rejeita project_task_id em objeto' do
    get '/api/v1/scheduled_actions', params: { project_task_id: { id: 'task-42' } },
                                     headers: { 'Accept' => 'application/json' }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig('error', 'code')).to eq(ApiErrorCodes::VALIDATION_ERROR)
  end

  it 'ignora mudança do vínculo em PATCH, como faz com process_run_id' do
    create_action(base_attrs.merge(task_link))
    action = ScheduledAction.find(response.parsed_body.dig('data', 'id'))

    patch "/api/v1/scheduled_actions/#{action.id}",
          params: { scheduled_action: { project_task_id: 'other-task', project_task_column_id: 'other-column' } }, as: :json

    expect(response).to have_http_status(:ok)
    expect(action.reload).to have_attributes(project_task_id: 'task-42', project_task_column_id: 'column-3',
                                             project_task_column_name: 'Em andamento')
  end

  it 'recusa coluna sem tarefa e vínculo simultâneo com execução' do
    create_action(base_attrs.merge(project_task_column_id: 'column-3'))
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig('error', 'details').to_s).to include('project_task_id')

    create_action(base_attrs.merge(task_link, process_run_id: 'run-42'))
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig('error', 'details').to_s).to include('cannot be linked with a process run')
  end

  it 'copia os três campos para a segunda ocorrência, encontrada pelo filtro' do
    create_action(base_attrs.merge(task_link, recurrence_type: 'daily'))
    first = ScheduledAction.find(response.parsed_body.dig('data', 'id'))
    first.update!(status: 'completed')

    next_action = first.create_next_occurrence
    get '/api/v1/scheduled_actions', params: { project_task_id: 'task-42' },
                                     headers: { 'Accept' => 'application/json' }

    expect(next_action).to have_attributes(project_task_id: 'task-42', project_task_column_id: 'column-3',
                                           project_task_column_name: 'Em andamento')
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch('data').map { |item| item.fetch('id') }).to contain_exactly(first.id, next_action.id)
  end

  it 'preserva replay de chave gravada sem campos de tarefa' do
    key = 'legacy-project-task-key'
    create_action(base_attrs, headers: { 'Idempotency-Key' => key })
    original_id = response.parsed_body.dig('data', 'id')

    expect { create_action(base_attrs, headers: { 'Idempotency-Key' => key }) }.not_to change(ScheduledAction, :count)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('data', 'id')).to eq(original_id)
  end

  it 'inclui os campos de tarefa na comparação de replay' do
    key = 'project-task-idempotency-key'
    create_action(base_attrs.merge(task_link), headers: { 'Idempotency-Key' => key })
    original_id = response.parsed_body.dig('data', 'id')

    expect { create_action(base_attrs.merge(task_link), headers: { 'Idempotency-Key' => key }) }
      .not_to change(ScheduledAction, :count)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('data', 'id')).to eq(original_id)

    create_action(base_attrs.merge(task_link, project_task_column_name: 'Revisão'), headers: { 'Idempotency-Key' => key })
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.dig('error', 'code')).to eq('IDEMPOTENCY_KEY_REUSED')
  end

  it 'mantém a criação e a resposta de ações sem vínculo' do
    create_action(base_attrs)

    expect(response).to have_http_status(:created)
    expect(response.parsed_body['data']).to include(
      'project_task_id' => nil,
      'project_task_column_id' => nil,
      'project_task_column_name' => nil
    )
  end
end
