# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'POST /api/v1/ritmo/whatsapp_messages', type: :request do
  let(:service_token) { 'ritmo-service-token' }
  let(:headers) { { 'X-Service-Token' => service_token } }
  let(:channel) do
    record = Channel::Whatsapp.new(provider: 'whatsapp_cloud', phone_number: "+1555#{SecureRandom.hex(3)}")
    record.save!(validate: false)
    record
  end
  let(:inbox) { Inbox.create!(channel: channel, name: 'Ritmo WhatsApp') }
  let(:contact) { Contact.create!(name: 'Ritmo Contact', phone_number: "+1555#{SecureRandom.hex(3)}") }
  let(:template) { MessageTemplate.create!(name: "ritmo-#{SecureRandom.hex(4)}", content: 'Olá {{1}}') }
  let(:ritmo) do
    { message_id: SecureRandom.uuid, workspace_id: SecureRandom.uuid, journey_id: nil, node_id: 'node-1', template_id: SecureRandom.uuid }
  end
  let(:payload) do
    { contact_id: contact.id, inbox_id: inbox.id, content: 'Olá',
      template_params: { id: template.id, processed_params: { '1' => 'Ana' } }, ritmo: ritmo }
  end

  around do |example|
    previous_service_token = ENV['EVOAI_CRM_API_TOKEN']
    ENV['EVOAI_CRM_API_TOKEN'] = service_token
    Current.reset
    example.run
  ensure
    ENV['EVOAI_CRM_API_TOKEN'] = previous_service_token
    Current.reset
  end

  def json_response
    JSON.parse(response.body)
  end

  it 'creates the outgoing message and stores its Ritmo envelope' do
    post '/api/v1/ritmo/whatsapp_messages', params: payload, headers: headers, as: :json

    expect(response).to have_http_status(:created)
    expect(json_response).to include('status' => 'sent')
    message = Message.find(json_response.fetch('message_id'))
    expect(message.conversation_id).to eq(json_response.fetch('conversation_id'))
    expect(message.additional_attributes.dig('ritmo', 'message_id')).to eq(ritmo[:message_id])
    expect(message.message_type).to eq('outgoing')
    expect(message.sender).not_to be_a(Contact)
    expect(message.conversation.contact_inbox.source_id).to eq(contact.phone_number.delete_prefix('+'))
  end

  it 'sends a template resolved by id to the WhatsApp provider with its language and processed parameters' do
    template.update!(language: 'en_US', content: 'Hello {{1}}')
    channel.update_column(:provider_config,
                          { 'api_key' => 'provider-token', 'phone_number_id' => 'phone-id', 'waba_id' => 'business-id' })
    channel.message_templates.create!(name: template.name, content: template.content, language: 'en_US')
    provider_response = double(success?: true,
                               parsed_response: { 'messages' => [{ 'id' => 'provider-message-1' }] },
                               body: '{"messages":[{"id":"provider-message-1"}]}')
    provider_payload = nil
    allow(HTTParty).to receive(:post) do |_url, options = {}, **keywords|
      provider_payload = JSON.parse(options.merge(keywords).fetch(:body))
      provider_response
    end

    post '/api/v1/ritmo/whatsapp_messages', params: payload, headers: headers, as: :json
    message = Message.find(json_response.fetch('message_id'))
    SendReplyJob.perform_now(message.id)

    expect(response).to have_http_status(:created)
    expect(provider_payload.dig('template', 'language', 'code')).to eq('en_US')
    expect(provider_payload.dig('template', 'components', 0, 'parameters')).to eq([
      { 'type' => 'text', 'text' => 'Ana' }
    ])
    expect(message.reload.additional_attributes.dig('template_params', 'language')).to eq('en_US')
  end

  it 'returns the existing message for a repeated Ritmo message id' do
    conversation = Conversation.create!(contact: contact, inbox: inbox,
                                        contact_inbox: ContactInbox.create!(contact: contact, inbox: inbox, source_id: contact.phone_number))
    original = Message.create!(conversation: conversation, inbox: inbox, message_type: :outgoing,
                               content: 'already sent', additional_attributes: { ritmo: ritmo.stringify_keys })

    post '/api/v1/ritmo/whatsapp_messages', params: payload, headers: headers, as: :json

    expect(response).to have_http_status(:ok)
    expect(json_response).to include('conversation_id' => conversation.id, 'message_id' => original.id, 'status' => 'sent')
    expect(conversation.messages.count).to eq(1)
  end

  it 'requires a valid service token' do
    post '/api/v1/ritmo/whatsapp_messages', params: payload, as: :json

    expect(response).to have_http_status(:unauthorized)
  end

  it 'returns 404 when the contact does not exist' do
    post '/api/v1/ritmo/whatsapp_messages', params: payload.merge(contact_id: SecureRandom.uuid), headers: headers, as: :json

    expect(response).to have_http_status(:not_found)
    expect(json_response).to eq('error' => 'contact_not_found')
  end

  it 'returns 404 when the inbox does not exist' do
    post '/api/v1/ritmo/whatsapp_messages', params: payload.merge(inbox_id: SecureRandom.uuid), headers: headers, as: :json

    expect(response).to have_http_status(:not_found)
    expect(json_response).to eq('error' => 'inbox_not_found')
  end

  it 'rejects free text outside the reply window' do
    conversation_count = Conversation.count
    contact_inbox_count = ContactInbox.count
    post '/api/v1/ritmo/whatsapp_messages', params: payload.except(:template_params), headers: headers, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(json_response).to eq('error' => 'outside_window')
    expect(Conversation.count).to eq(conversation_count)
    expect(ContactInbox.count).to eq(contact_inbox_count)
  end

  it 'rejects a non-WhatsApp inbox' do
    api_inbox = Inbox.create!(channel: Channel::Api.create!, name: 'API Inbox')
    post '/api/v1/ritmo/whatsapp_messages', params: payload.merge(inbox_id: api_inbox.id), headers: headers, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(json_response).to eq('error' => 'not_whatsapp_inbox')
  end
end
