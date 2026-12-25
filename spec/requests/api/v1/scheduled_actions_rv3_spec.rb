# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Scheduled actions RV-3', type: :request do
  let(:user) do
    User.create!(name: 'RV3', email: "rv3-#{SecureRandom.hex(8)}@example.com").tap do |u|
      role = Role.find_or_create_by!(key: 'agent') { |r| r.name = 'Agent' }
      UserRole.create!(user: u, role: role)
    end
  end
  let(:contact) { Contact.create!(name: 'RV3') }
  let(:attrs) do
    { contact_id: contact.id, action_type: 'execute_webhook', scheduled_for: 1.hour.from_now.iso8601,
      payload: { webhook_url: 'https://example.test', data: { a: 1, b: 2 } } }
  end
  let(:headers) { { 'Idempotency-Key' => 'rv3-key' } }
  let(:action) do
    ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'execute_webhook',
                            payload: { webhook_url: 'https://example.test' }, scheduled_for: 1.hour.from_now,
                            status: 'failed', retry_count: 3, error_message: 'falha')
  end

  before do
    actor = user
    allow_any_instance_of(Api::BaseController).to receive(:authenticate_request!) do
      Current.user = actor
      Current.evo_permission_cache ||= {}
    end
  end
  after { Current.reset }

  it 'recupera o estado atual com corpo reordenado e não expõe os campos internos' do
    post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, headers: headers, as: :json
    expect(response).to have_http_status(:created)
    id = response.parsed_body.dig('data', 'id')
    record = ScheduledAction.find(id)
    record.update!(status: 'completed')
    reordered = attrs.merge(payload: { data: { b: 2, a: 1 }, webhook_url: 'https://example.test' })
    expect { post '/api/v1/scheduled_actions', params: { scheduled_action: reordered }, headers: headers, as: :json }
      .not_to change(ScheduledAction, :count)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['data']).to include('id' => id, 'status' => 'completed', 'execution_attempt' => 0)
    expect(response.parsed_body['data']).not_to have_key('idempotency_key')
    expect(response.parsed_body['data']).not_to have_key('idempotency_fingerprint')
  end

  it 'recusa chave reutilizada para corpo diferente e confere permissão antes de recuperar' do
    post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, headers: headers, as: :json
    post '/api/v1/scheduled_actions', params: { scheduled_action: attrs.merge(max_retries: 8) }, headers: headers, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.dig('error', 'code')).to eq('IDEMPOTENCY_KEY_REUSED')
    allow_any_instance_of(ScheduledActionPolicy).to receive(:create?).and_return(false)
    post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, headers: headers, as: :json
    # O CRM responde 401 quando a política nega (RequestExceptionHandler).
    expect(response).to have_http_status(:unauthorized)
    expect(response.parsed_body['data']).to be_nil
  end

  it 'valida tamanho da chave e mantém criação sem chave independente' do
    ['', 'x' * 201].each do |key|
      post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, headers: { 'Idempotency-Key' => key }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end
    expect { 2.times { post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, as: :json } }
      .to change(ScheduledAction, :count).by(2)
  end

  it 'recupera o vencedor após violação do índice único' do
    post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, headers: headers, as: :json
    id = response.parsed_body.dig('data', 'id')
    calls = 0
    allow(ScheduledAction).to receive(:find_by).and_wrap_original do |method, *args|
      calls += 1
      calls == 1 ? nil : method.call(*args)
    end
    expect { post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, headers: headers, as: :json }
      .not_to change(ScheduledAction, :count)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('data', 'id')).to eq(id)
  end

  it 'isola a chave por criador' do
    post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, headers: headers, as: :json
    other = User.create!(name: 'Outro', email: "rv3-other-#{SecureRandom.hex(8)}@example.com")
    role = Role.find_by!(key: 'agent')
    UserRole.create!(user: other, role: role)
    allow_any_instance_of(Api::BaseController).to receive(:authenticate_request!) do
      Current.user = other
      Current.evo_permission_cache ||= {}
    end
    expect { post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, headers: headers, as: :json }
      .to change(ScheduledAction, :count).by(1)
    expect(response).to have_http_status(:created)
  end

  it 'usa o usuário de sistema para idempotência de chamadas de serviço' do
    system_user = User.find_by(email: 'system@evoai.app') || User.create!(name: 'Sistema', email: 'system@evoai.app')
    allow_any_instance_of(Api::BaseController).to receive(:authenticate_request!) do
      Current.user = nil
      Current.service_authenticated = true
      Current.evo_permission_cache ||= {}
    end
    post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, headers: headers, as: :json
    expect(response).to have_http_status(:created)
    id = response.parsed_body.dig('data', 'id')
    expect(ScheduledAction.find(id).created_by).to eq(system_user.id)
    expect { post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, headers: headers, as: :json }
      .not_to change(ScheduledAction, :count)
    expect(response).to have_http_status(:ok)
  end

  it 'não permite definir execution_attempt na criação nem na edição' do
    post '/api/v1/scheduled_actions', params: { scheduled_action: attrs.merge(execution_attempt: 99) }, as: :json
    record = ScheduledAction.find(response.parsed_body.dig('data', 'id'))
    expect(record.execution_attempt).to eq(0)
    patch "/api/v1/scheduled_actions/#{record.id}", params: { scheduled_action: { execution_attempt: 99 } }, as: :json
    expect(record.reload.execution_attempt).to eq(1)
  end

  it 'recusa versão antiga mesmo após nova falha e valida o tipo' do
    original = action.attributes
    post "/api/v1/scheduled_actions/#{action.id}/retry", params: { execution_attempt: '1.5' }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(action.reload.attributes).to eq(original)
    action.update_column(:execution_attempt, 2)
    original = action.reload.attributes
    post "/api/v1/scheduled_actions/#{action.id}/retry", params: { execution_attempt: 0 }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.dig('error', 'code')).to eq('ACTION_CHANGED')
    expect(action.reload.attributes).to eq(original)
  end

  it 'não repete um retry cuja resposta se perdeu após uma nova falha' do
    allow(ScheduledActionsProcessorJob).to receive(:perform_later).and_return(true)
    post "/api/v1/scheduled_actions/#{action.id}/retry", params: { execution_attempt: 0 }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig('data', 'execution_attempt')).to eq(1)
    action.update_columns(status: 'failed', execution_attempt: 2, error_message: 'A entrega pode ter ocorrido')
    original = action.reload.attributes
    post "/api/v1/scheduled_actions/#{action.id}/retry", params: { execution_attempt: 0 }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(action.reload.attributes).to eq(original)
    expect(ScheduledActionsProcessorJob).to have_received(:perform_later).once
  end

  it 'edita com a versão atual' do
    date = 2.hours.from_now.change(usec: 0)
    patch "/api/v1/scheduled_actions/#{action.id}",
          params: { execution_attempt: 0, scheduled_action: { scheduled_for: date.iso8601, payload: { webhook_url: 'https://novo.example.test' } } }, as: :json
    expect(response).to have_http_status(:ok)
    expect(action.reload).to have_attributes(status: 'scheduled', execution_attempt: 1, scheduled_for: date,
                                             payload: { 'webhook_url' => 'https://novo.example.test' })
  end

  it 'recusa edição antiga depois de retry aceito e nova falha sem alterar a ação' do
    allow(ScheduledActionsProcessorJob).to receive(:perform_later).and_return(true)
    post "/api/v1/scheduled_actions/#{action.id}/retry", params: { execution_attempt: 0 }, as: :json
    expect(response).to have_http_status(:ok)
    action.update_columns(status: 'failed', execution_attempt: 2, error_message: 'A entrega pode ter ocorrido')
    original = action.reload.attributes
    patch "/api/v1/scheduled_actions/#{action.id}",
          params: { execution_attempt: 0, scheduled_action: { scheduled_for: 2.hours.from_now.iso8601, payload: { webhook_url: 'https://novo.example.test' } } }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.dig('error', 'code')).to eq('ACTION_CHANGED')
    expect(action.reload.attributes).to eq(original)
  end

  it 'valida o tipo da versão na edição sem alterar a ação' do
    original = action.attributes
    patch "/api/v1/scheduled_actions/#{action.id}",
          params: { execution_attempt: '1.5', scheduled_action: { scheduled_for: 2.hours.from_now.iso8601 } }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(action.reload.attributes).to eq(original)
  end

  it 'prioriza o conflito de versão sobre as regras de edição' do
    action.update!(status: 'completed', execution_attempt: 2)
    original = action.reload.attributes
    patch "/api/v1/scheduled_actions/#{action.id}", params: { execution_attempt: 0, scheduled_action: {} }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.dig('error', 'code')).to eq('ACTION_CHANGED')
    expect(action.reload.attributes).to eq(original)
  end

  it 'mantém a edição sem versão no nível superior' do
    date = 2.hours.from_now.change(usec: 0)
    patch "/api/v1/scheduled_actions/#{action.id}", params: { scheduled_action: { scheduled_for: date.iso8601 } }, as: :json
    expect(response).to have_http_status(:ok)
    expect(action.reload).to have_attributes(status: 'scheduled', execution_attempt: 1, scheduled_for: date)
  end

  it 'filtra os campos internos na inspeção do modelo' do
    post '/api/v1/scheduled_actions', params: { scheduled_action: attrs }, headers: headers, as: :json
    record = ScheduledAction.find(response.parsed_body.dig('data', 'id'))
    expect(record.inspect).not_to include(record.idempotency_key, record.idempotency_fingerprint)
  end

  [false, :exception, :accepted_then_error].each do |failure|
    it "mantém o retry e o cron executa uma vez quando a fila retorna #{failure}" do
      action.update_column(:scheduled_for, 1.minute.ago)
      accepted_jobs = []
      allow(ScheduledActionsProcessorJob).to receive(:perform_later) do |id|
        accepted_jobs << ScheduledActionsProcessorJob.new(id) if failure == :accepted_then_error
        raise 'fila indisponível' if failure != false
        false
      end
      allow(HTTParty).to receive(:post).and_return(double(code: 200, body: 'ok', success?: true))
      post "/api/v1/scheduled_actions/#{action.id}/retry", params: { execution_attempt: 0 }, as: :json
      expect(response).to have_http_status(:ok)
      expect(action.reload).to have_attributes(status: 'scheduled', execution_attempt: 1)
      ScheduledActionsProcessorJob.perform_now
      expect(accepted_jobs.size).to eq(1) if failure == :accepted_then_error
      accepted_jobs.each(&:perform_now)
      expect(HTTParty).to have_received(:post).once
      expect(action.reload.status).to eq('completed')
    end
  end

  it 'não copia a chave para a próxima ocorrência' do
    post '/api/v1/scheduled_actions', params: { scheduled_action: attrs.merge(recurrence_type: 'daily') }, headers: headers, as: :json
    record = ScheduledAction.find(response.parsed_body.dig('data', 'id'))
    record.update!(status: 'completed')
    next_record = record.create_next_occurrence
    expect(next_record).to have_attributes(idempotency_key: nil, idempotency_fingerprint: nil)
  end
end
