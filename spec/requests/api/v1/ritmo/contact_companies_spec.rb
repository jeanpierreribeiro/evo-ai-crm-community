# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'GET /api/v1/ritmo/contact_companies', type: :request do
  let(:service_token) { 'ritmo-service-token' }
  let(:headers) { { 'X-Service-Token' => service_token } }

  before { ENV['EVOAI_CRM_API_TOKEN'] = service_token }

  after do
    ENV.delete('EVOAI_CRM_API_TOKEN')
    Current.reset
  end

  def json_response
    JSON.parse(response.body)
  end

  it 'returns existing people with and without companies, excluding other contacts and missing ids' do
    person_with_company = Contact.create!(name: 'Pessoa vinculada', type: 'person')
    person_without_company = Contact.create!(name: 'Pessoa livre', type: 'person')
    company = Contact.create!(name: 'Acme', type: 'company')
    group = Contact.create!(name: 'Equipe', type: 'group')
    ContactCompany.create!(contact: person_with_company, company: company)

    get '/api/v1/ritmo/contact_companies', params: {
      contact_ids: [person_with_company.id, person_without_company.id, company.id, group.id, SecureRandom.uuid]
    }, headers: headers

    expect(response).to have_http_status(:ok)
    expect(json_response.fetch('data')).to contain_exactly(
      { 'contact_id' => person_with_company.id, 'companies' => [{ 'id' => company.id, 'name' => 'Acme', 'type' => 'company' }] },
      { 'contact_id' => person_without_company.id, 'companies' => [] }
    )
  end

  it 'rejects missing or empty ids' do
    get '/api/v1/ritmo/contact_companies', headers: headers
    expect(response).to have_http_status(:bad_request)
    expect(json_response).to eq('error' => 'invalid_contact_ids')

    get '/api/v1/ritmo/contact_companies', params: { contact_ids: [] }, headers: headers
    expect(response).to have_http_status(:bad_request)
    expect(json_response).to eq('error' => 'invalid_contact_ids')

    get '/api/v1/ritmo/contact_companies', params: { contact_ids: [''] }, headers: headers
    expect(response).to have_http_status(:bad_request)
    expect(json_response).to eq('error' => 'invalid_contact_ids')

    get '/api/v1/ritmo/contact_companies?contact_ids[]=', headers: headers
    expect(response).to have_http_status(:bad_request)
    expect(json_response).to eq('error' => 'invalid_contact_ids')
  end

  it 'rejects more than 100 ids' do
    get '/api/v1/ritmo/contact_companies', params: { contact_ids: Array.new(101) { SecureRandom.uuid } }, headers: headers

    expect(response).to have_http_status(:bad_request)
    expect(json_response).to eq('error' => 'invalid_contact_ids')
  end

  it 'requires a valid service token' do
    get '/api/v1/ritmo/contact_companies', params: { contact_ids: [SecureRandom.uuid] }

    expect(response).to have_http_status(:unauthorized)
  end
end
