# frozen_string_literal: true

require 'rails_helper'
require 'webmock/rspec'

RSpec.describe Ritmo::Client do
  let(:url) { 'http://ritmo.test/api/v1/ritmo' }
  let(:client) do
    described_class.new(api_url: url, write_key: 'Basic write-key', admin_api_key: 'admin-key', workspace_id: 'ws-1')
  end

  it 'posts identify and track to the public routes with Basic authorization' do
    identify = stub_request(:post, "#{url}/public/apps/identify")
               .with(headers: { 'authorization' => 'Basic write-key' }).to_return(status: 204)
    track = stub_request(:post, "#{url}/public/apps/track")
            .with(headers: { 'authorization' => 'Basic write-key' }).to_return(status: 204)
    client.identify(messageId: 'id', userId: 'crm:1', traits: {})
    client.track(messageId: 'id', userId: 'crm:1', event: 'test')
    expect(identify).to have_been_requested
    expect(track).to have_been_requested
  end

  it 'posts group to the public route with Basic authorization' do
    request = stub_request(:post, "#{url}/public/apps/group")
              .with(
                headers: { 'authorization' => 'Basic write-key' },
                body: { groupId: 'crm-company:9', userId: 'crm:1', assigned: true }.to_json
              ).to_return(status: 204)
    client.group(groupId: 'crm-company:9', userId: 'crm:1', assigned: true)
    expect(request).to have_been_requested
  end

  it 'adds Basic when the configured write key has no scheme prefix' do
    request = stub_request(:post, "#{url}/public/apps/identify")
              .with(headers: { 'authorization' => 'Basic raw-key' }).to_return(status: 204)
    described_class.new(api_url: url, write_key: 'raw-key').identify({ messageId: 'id', userId: 'crm:1' })
    expect(request).to have_been_requested
  end

  it 'uses the admin authorization scheme and workspace when deleting users' do
    request = stub_request(:delete, "#{url}/admin/users").with(
      headers: { 'authorization' => 'Bearer admin-key' },
      body: { workspaceId: 'ws-1', userIds: ['crm:1'] }
    ).to_return(status: 204)
    client.delete_users(['crm:1'])
    expect(request).to have_been_requested
  end

  it 'marks server errors retryable and 4xx errors permanent' do
    stub_request(:post, "#{url}/public/apps/track").to_return(status: 503)
    expect { client.track({}) }.to raise_error(Ritmo::Client::HTTPError) { |error| expect(error.retryable).to be(true) }
    stub_request(:post, "#{url}/public/apps/identify").to_return(status: 422)
    expect { client.identify({}) }.to raise_error(Ritmo::Client::HTTPError) { |error| expect(error.retryable).to be(false) }
    stub_request(:post, "#{url}/public/apps/group").to_return(status: 400)
    expect { client.group({}) }.to raise_error(Ritmo::Client::HTTPError) { |error| expect(error.code).to eq(400) }
  end

  it 'retries request timeouts and rate limits but not other client errors' do
    [408, 429].each do |code|
      stub_request(:post, "#{url}/public/apps/track").to_return(status: code)
      expect { client.track({}) }.to raise_error(Ritmo::Client::HTTPError) do |error|
        expect(error.code).to eq(code)
        expect(error.retryable).to be(true)
      end
    end
    stub_request(:post, "#{url}/public/apps/track").to_return(status: 422)
    expect { client.track({}) }.to raise_error(Ritmo::Client::HTTPError) { |error| expect(error.retryable).to be(false) }
  end

  it 'does not raise if deletion is disabled due to a missing admin key' do
    no_admin = described_class.new(api_url: url, write_key: 'key', admin_api_key: nil)
    expect(no_admin.delete_users(['crm:1'])).to be_nil
  end
end
