# frozen_string_literal: true

module Api
  module V1
    module Ritmo
      class WhatsappMessagesController < Api::BaseController
        def create
          return render json: { error: 'unauthorized' }, status: :unauthorized unless service_authenticated?

          result = ::Ritmo::WhatsappMessageSender.new(params.to_unsafe_h).call
          render json: result[:body], status: result[:status]
        rescue ::Ritmo::WhatsappMessageSender::Error => e
          render json: { error: e.code }, status: e.status
        end
      end
    end
  end
end
