# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Ritmo contact PII scope', type: :request do
  let(:shared_token) { 'shared-service-token' }
  let(:ritmo_token) { 'ritmo-dedicated-token' }
  let(:headers) { { 'X-Service-Token' => ritmo_token } }
  let(:contact) do
    Contact.create!(name: '5511999998888', email: 'ana.silva@example.com', phone_number: '+5511999998888')
  end
  let(:company) do
    Contact.create!(type: 'company', name: 'Acme', email: 'financeiro@acme.example', phone_number: '+551133334444')
  end
  let(:inbox) { Inbox.create!(name: 'PII inbox', channel: Channel::Api.create!) }

  before do
    @previous_shared_token = ENV['EVOAI_CRM_API_TOKEN']
    @previous_ritmo_token = ENV['RITMO_CRM_SYNC_TOKEN']
    ENV['EVOAI_CRM_API_TOKEN'] = shared_token
    ENV['RITMO_CRM_SYNC_TOKEN'] = ritmo_token
    Current.account = { 'settings' => { 'mask_contact_pii' => true } }
    allow(RuntimeConfig).to receive(:account).and_return(Current.account)
    contact.companies << company
    ContactInbox.create!(contact: contact, inbox: inbox, source_id: 'ana.silva@example.com')
  end

  after do
    ENV['EVOAI_CRM_API_TOKEN'] = @previous_shared_token
    ENV['RITMO_CRM_SYNC_TOKEN'] = @previous_ritmo_token
    Current.reset
  end

  def response_data
    JSON.parse(response.body).fetch('data')
  end

  it 'returns unmasked PII and related identifiers to the dedicated Ritmo token on the contact list' do
    get '/api/v1/contacts', params: { include_contact_inboxes: true }, headers: { 'X-Service-Token' => ritmo_token }

    expect(response).to have_http_status(:ok)
    serialized = response_data.fetch(0)
    expect(serialized['email']).to eq(contact.email)
    expect(serialized['phone_number']).to eq(contact.phone_number)
    expect(serialized.dig('contact_inboxes', 0, 'source_id')).to eq('ana.silva@example.com')
  end

  it 'keeps PII masked for the shared service token on the contact list' do
    get '/api/v1/contacts', headers: { 'X-Service-Token' => shared_token }

    expect(response).to have_http_status(:ok)
    expect(response_data.find { |row| row['id'] == contact.id }['email']).not_to eq(contact.email)
  end

  it 'keeps PII masked for the shared service token on search' do
    get '/api/v1/contacts/search', params: { q: 'ana.silva' }, headers: { 'X-Service-Token' => shared_token }

    expect(response).to have_http_status(:ok)
    expect(response_data.find { |row| row['id'] == contact.id }['email']).not_to eq(contact.email)
  end

  it 'treats equal dedicated and shared tokens as shared credentials and warns once' do
    ENV['RITMO_CRM_SYNC_TOKEN'] = shared_token
    allow(Rails.logger).to receive(:warn).and_call_original

    get '/api/v1/contacts/search', params: { q: 'ana.silva' }, headers: { 'X-Service-Token' => shared_token }

    expect(response).to have_http_status(:ok)
    expect(response_data.find { |row| row['id'] == contact.id }['email']).not_to eq(contact.email)
    expect(Rails.logger).to have_received(:warn).once.with(/RITMO_CRM_SYNC_TOKEN.*EVOAI_CRM_API_TOKEN/)
  end

  it 'rejects the dedicated Ritmo token on contact search' do
    get '/api/v1/contacts/search', params: { q: 'ana.silva' }, headers: headers

    expect(response).to have_http_status(:unauthorized)
  end

  it 'does not authenticate with an empty Ritmo token configuration' do
    ENV['RITMO_CRM_SYNC_TOKEN'] = ''

    get '/api/v1/contacts', headers: { 'X-Service-Token' => ritmo_token }

    expect(response).to have_http_status(:unauthorized)
  end

  it 'rejects the dedicated Ritmo token on show' do
    get "/api/v1/contacts/#{contact.id}", headers: headers
    expect(response).to have_http_status(:unauthorized)
  end

  it 'rejects the dedicated Ritmo token on create' do
    post '/api/v1/contacts', params: { name: 'Novo contato' }, headers: headers
    expect(response).to have_http_status(:unauthorized)
  end

  it 'rejects the dedicated Ritmo token on update' do
    patch "/api/v1/contacts/#{contact.id}", params: { name: 'Alterado' }, headers: headers
    expect(response).to have_http_status(:unauthorized)
  end

  it 'rejects the dedicated Ritmo token on destroy' do
    delete "/api/v1/contacts/#{contact.id}", headers: headers
    expect(response).to have_http_status(:unauthorized)
  end

  it 'keeps PII masked for a common authenticated user' do
    user = User.create!(name: 'PII Agent', email: "pii-agent-#{SecureRandom.hex(4)}@example.com")
    allow_any_instance_of(Api::BaseController).to receive(:authenticate_request!) do
      Current.user = user
      Current.evo_permission_cache ||= {}
    end
    allow_any_instance_of(EvoAuthService).to receive(:check_user_permission).and_return(true)

    get '/api/v1/contacts'

    expect(response).to have_http_status(:ok)
    expect(response_data.find { |row| row['id'] == contact.id }['email']).not_to eq(contact.email)
  end
end
