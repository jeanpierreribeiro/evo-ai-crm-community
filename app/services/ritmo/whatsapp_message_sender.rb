# frozen_string_literal: true

module Ritmo
  class WhatsappMessageSender
    class Error < StandardError
      attr_reader :code, :status

      def initialize(code, status)
        @code = code
        @status = status
      end
    end

    def initialize(params)
      @params = params.with_indifferent_access
    end

    def call
      validate_params!
      ritmo = @params[:ritmo].to_h.stringify_keys
      existing = Message.where("additional_attributes -> 'ritmo' ->> 'message_id' = ?", ritmo['message_id']).first
      return response(existing, 200) if existing

      contact = Contact.find_by(id: @params[:contact_id]) || raise(Error.new('contact_not_found', :not_found))
      inbox = Inbox.find_by(id: @params[:inbox_id]) || raise(Error.new('inbox_not_found', :not_found))
      raise Error.new('not_whatsapp_inbox', :unprocessable_entity) unless inbox.channel_type == 'Channel::Whatsapp'
      raise Error.new('contact_without_phone', :unprocessable_entity) if contact.phone_number.blank?

      message = Message.transaction do
        contact_inbox = ContactInbox.find_by(contact: contact, inbox: inbox)
        contact_inbox ||= ContactInbox.create!(contact: contact, inbox: inbox, source_id: contact.phone_number.to_s.delete_prefix('+'))
        conversation = Conversation.where(contact_id: contact.id, inbox_id: inbox.id).where.not(status: :resolved).order(created_at: :desc).first
        conversation ||= Conversation.create!(contact: contact, inbox: inbox, contact_inbox: contact_inbox)
        if !conversation.can_reply? && @params[:template_params].blank?
          raise Error.new('outside_window', :unprocessable_entity)
        end

        built = Messages::MessageBuilder.new(nil, conversation, {
          inbox_id: inbox.id, message_type: :outgoing, content: @params[:content].to_s,
          template_params: @params[:template_params]
        }.compact).perform
        built.update!(additional_attributes: (built.additional_attributes || {}).merge('ritmo' => ritmo))
        built
      end
      response(message, 201)
    rescue ActionController::ParameterMissing, ActiveRecord::RecordInvalid
      raise Error.new('invalid_params', :unprocessable_entity)
    end

    private

    def validate_params!
      ritmo = @params[:ritmo]
      valid_ritmo = ritmo.is_a?(Hash) && ritmo['message_id'].present? && ritmo['workspace_id'].present? && ritmo['template_id'].present?
      valid_content = @params[:content].present? || @params[:template_params].present?
      raise Error.new('invalid_params', :unprocessable_entity) unless @params[:contact_id].present? && @params[:inbox_id].present? && valid_ritmo && valid_content
      raise Error.new('invalid_params', :unprocessable_entity) if @params[:template_params].present? && !@params[:template_params].is_a?(Hash)
    end

    def response(message, status)
      { status: status, body: { conversation_id: message.conversation_id, message_id: message.id, status: 'sent' } }
    end
  end
end
