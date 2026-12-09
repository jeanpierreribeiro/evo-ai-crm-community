# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Contacts::BulkTransferService do
  let(:contact) { Contact.create!(name: 'Ana Souza', type: 'person') }
  let(:from_company) { Contact.create!(name: 'Empresa anterior', type: 'company') }
  let(:to_company) { Contact.create!(name: 'Empresa nova', type: 'company') }

  let(:recorder) do
    Class.new do
      attr_reader :created, :deleted

      def initialize
        @created = []
        @deleted = []
      end

      def contact_company_created(event)
        @created << event[:data]
      end

      def contact_company_deleted(event)
        @deleted << event[:data]
      end
    end.new
  end

  it 'transfers a contact and publishes company link deletion and creation events' do
    ContactCompany.create!(contact: contact, company: from_company)

    result = nil
    Wisper.subscribe(recorder) do
      result = described_class.new(contact_ids: [contact.id], from_company_id: from_company.id,
                                   to_company_id: to_company.id).perform
    end

    expect(result).to include(success: true, transferred_count: 1)
    expect(recorder.deleted).to include(hash_including(contact_id: contact.id, company_id: from_company.id))
    expect(recorder.created).to include(hash_including(contact_id: contact.id, company_id: to_company.id))
    expect(contact.reload.companies).to contain_exactly(to_company)
  end
end
