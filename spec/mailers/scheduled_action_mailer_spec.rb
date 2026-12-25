# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ScheduledActionMailer do
  class RaisingScheduledActionDelivery
    def initialize(_settings = {}); end

    def deliver!(_message)
      raise Net::SMTPSyntaxError.new('simulated SMTP syntax error')
    end
  end

  around do |example|
    previous_delivery_method = ActionMailer::Base.delivery_method
    ActionMailer::Base.delivery_method = :test
    example.run
  ensure
    ActionMailer::Base.delivery_method = previous_delivery_method
  end

  describe '#send_email' do
    it 'delivers escaped HTML and a plain text body through the test adapter' do
      ActionMailer::Base.deliveries.clear
      described_class.send_email(to: 'contact@example.test', subject: 'Assunto',
                                 body: "linha um\n<script>alert(1)</script>").deliver_now

      delivered = ActionMailer::Base.deliveries.last
      expect(delivered.to).to eq(['contact@example.test'])
      expect(delivered.text_part.body.decoded).to include("linha um\n<script>alert(1)</script>")
      expect(delivered.html_part.body.decoded).to include('<br')
      expect(delivered.html_part.body.decoded).to include('&lt;script&gt;')
    end

    it 'lets SMTP syntax errors reach the caller' do
      delivery = described_class.send_email(to: 'contact@example.test', subject: 'Assunto', body: 'Body')
      delivery.message.delivery_method(RaisingScheduledActionDelivery)

      expect { delivery.deliver_now }.to raise_error(Net::SMTPSyntaxError, /simulated SMTP syntax error/)
    end
  end
end
