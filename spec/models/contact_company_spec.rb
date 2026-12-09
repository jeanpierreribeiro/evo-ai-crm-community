# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ContactCompany do
  let(:person) { Contact.create!(name: 'Ana Souza', email: 'ana@example.com', type: 'person') }
  let(:company) { Contact.create!(name: 'Acme Ltda', type: 'company') }

  # Coletor simples: recebe qualquer evento publicado e guarda os que interessam.
  let(:recorder) do
    Class.new do
      attr_reader :events

      def initialize
        @events = []
      end

      def contact_company_created(event)
        @events << [:created, event[:data]]
      end

      def contact_company_deleted(event)
        @events << [:deleted, event[:data]]
      end
    end.new
  end

  def events_of(kind)
    recorder.events.select { |name, _| name == kind }.map(&:second)
  end

  it 'publishes contact_company_created with the link, contact and company' do
    Wisper.subscribe(recorder) do
      described_class.create!(contact: person, company: company)
    end

    data = events_of(:created).last
    expect(data).to include(contact: person, company: company, contact_id: person.id, company_id: company.id)
    expect(data[:contact_company]).to be_a(described_class)
  end

  it 'publishes contact_company_deleted with the ids of the removed link' do
    link = described_class.create!(contact: person, company: company)

    Wisper.subscribe(recorder) do
      link.destroy!
    end

    data = events_of(:deleted).last
    expect(data).to include(contact_id: person.id, company_id: company.id)
    expect(data[:contact_company].id).to eq(link.id)
  end

  it 'publishes contact_company_deleted when a contact removes a company' do
    described_class.create!(contact: person, company: company)

    Wisper.subscribe(recorder) do
      expect(person.remove_company(company)).to be(true)
    end

    expect(events_of(:deleted).last).to include(contact_id: person.id, company_id: company.id)
    expect(person.contact_companies).to be_empty
  end

  it 'publishes again when the same link is created once more' do
    link = described_class.create!(contact: person, company: company)
    Wisper.subscribe(recorder) do
      link.destroy!
      described_class.create!(contact: person, company: company)
    end

    expect(events_of(:created).size).to eq(1)
    expect(events_of(:deleted).size).to eq(1)
    expect(events_of(:created).last[:contact_company].id).not_to eq(link.id)
  end
end
