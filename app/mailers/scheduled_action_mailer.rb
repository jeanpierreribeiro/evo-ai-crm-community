# frozen_string_literal: true

class ScheduledActionMailer < ApplicationMailer
  include ActionView::Helpers::TextHelper

  rescue_from(*ExceptionList::SMTP_EXCEPTIONS) { |error| raise error }

  def send_email(to:, subject:, body:, from: nil, contact_id: nil)
    @body = body.to_s
    @contact = Contact.find_by(id: contact_id)
    mail(to: to, from: from.presence || ApplicationMailer.get_mailer_sender_email, subject: subject, layout: false) do |format|
      format.text { render template: 'scheduled_action_mailer/send_email', formats: [:text] }
      format.html { render html: simple_format(ERB::Util.html_escape(@body)) }
    end
  end
end
