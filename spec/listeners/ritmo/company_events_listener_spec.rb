# frozen_string_literal: true

require 'rails_helper'
require 'sidekiq/testing'

RSpec.describe Ritmo::CompanyEventsListener do
  let(:listener) { described_class.new }
  let(:company) { instance_double(Contact, id: 'company-9', name: 'Acme Ltda') }
  let(:link) do
    instance_double(ContactCompany, id: 'link-1', contact_id: 'contact-1', company_id: 'company-9', company: company)
  end

  before do
    Sidekiq::Testing.fake!
    Ritmo::PublishEventWorker.clear
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('RITMO_ENABLED', false).and_return('true')
  end

  after { Ritmo::PublishEventWorker.clear }

  def job_args
    Ritmo::PublishEventWorker.jobs.map { |job| job['args'] }
  end

  it 'does not enqueue while the integration gate is off' do
    allow(ENV).to receive(:fetch).with('RITMO_ENABLED', false).and_return('false')

    listener.contact_company_created(data: { contact_company: link, company: company })
    listener.contact_company_deleted(data: { contact_company: link })

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
  end

  it 'groups the contact under the company on the link creation' do
    listener.contact_company_created(data: { contact_company: link, company: company })

    kind, payload = job_args.first
    expect(kind).to eq('group')
    expect(payload).to include(
      'groupId' => 'crm-company:company-9',
      'userId' => 'crm:contact-1',
      'assigned' => true,
      'traits' => { 'name' => 'Acme Ltda', 'crmCompanyId' => 'company-9' }
    )
    expect(payload['messageId']).to match(/\A[0-9a-f-]{36}\z/)
  end

  it 'unassigns the group on the link removal, without group traits' do
    listener.contact_company_deleted(data: { contact_company: link })

    kind, payload = job_args.first
    expect(kind).to eq('group')
    expect(payload).to include('groupId' => 'crm-company:company-9', 'userId' => 'crm:contact-1', 'assigned' => false)
    expect(payload).not_to have_key('traits')
    expect(payload['messageId']).to match(/\A[0-9a-f-]{36}\z/)
  end

  it 'reads the ids from the event when the link record is not passed' do
    listener.contact_company_deleted(data: { contact_id: 'contact-1', company_id: 'company-9' })

    expect(job_args.first.second).to include('groupId' => 'crm-company:company-9', 'userId' => 'crm:contact-1')
  end

  it 'looks the company up when the event carries only the ids' do
    allow(Contact).to receive(:find_by).with(id: 'company-9').and_return(company)

    listener.contact_company_created(data: { contact_id: 'contact-1', company_id: 'company-9' })

    expect(job_args.first.second['traits']).to eq('name' => 'Acme Ltda', 'crmCompanyId' => 'company-9')
  end

  it 'keeps a deterministic messageId per link and direction' do
    2.times { listener.contact_company_created(data: { contact_company: link, company: company }) }
    listener.contact_company_deleted(data: { contact_company: link })

    created, repeated, deleted = job_args.map(&:second)
    expect(created['messageId']).to eq(repeated['messageId'])
    expect(created['messageId']).not_to eq(deleted['messageId'])
  end

  it 'ignores the Dispatcher envelope and links without ids' do
    listener.contact_company_created(Events::Base.new('contact_company.created', Time.zone.now, {}))
    listener.contact_company_created(data: { contact_company: instance_double(ContactCompany, contact_id: nil, company_id: nil) })

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
  end

  it 'logs and swallows failures so the model callback never breaks' do
    allow(Contact).to receive(:find_by).and_raise(StandardError, 'boom')
    allow(Rails.logger).to receive(:error)

    expect do
      listener.contact_company_created(data: { contact_id: 'contact-1', company_id: 'company-9' })
    end.not_to raise_error
    expect(Rails.logger).to have_received(:error).with(/CompanyEventsListener#contact_company_created failed/)
  end
end
