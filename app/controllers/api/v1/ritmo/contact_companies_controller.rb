# frozen_string_literal: true

module Api
  module V1
    module Ritmo
      class ContactCompaniesController < Api::BaseController
        before_action :require_service_token!

        def index
          ids = params[:contact_ids]
          unless ids.is_a?(Array) && ids.any? && ids.size <= 100 && ids.all? { |id| id.to_s.present? }
            return render json: { error: 'invalid_contact_ids' }, status: :bad_request
          end

          contacts = Contact.where(id: ids, type: 'person').preload(:companies)
          data = contacts.map do |contact|
            {
              contact_id: contact.id,
              companies: contact.companies.map { |company| { id: company.id, name: company.name, type: company.type } }
            }
          end

          render json: { data: data }, status: :ok
        end

        private

        def require_service_token!
          return if service_authenticated?

          render json: { error: 'service_token_required' }, status: :unauthorized
        end
      end
    end
  end
end
