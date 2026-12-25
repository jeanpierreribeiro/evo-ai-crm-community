# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ScheduledActionsProcessorJob do
  self.use_transactional_tests = false
  let(:user) { User.create!(name: 'Processor', email: "processor-#{SecureRandom.hex(4)}@example.com") }
  let(:contact) { Contact.create!(name: 'Processor contact') }

  after do
    action_ids = ScheduledAction.where(created_by: user.id).pluck(:id) if user&.persisted?
    ScheduledActionExecutionLog.where(scheduled_action_id: action_ids).delete_all if action_ids.present?
    ScheduledActionNotification.where(scheduled_action_id: action_ids).delete_all if action_ids.present?
    ScheduledAction.where(id: action_ids).delete_all if action_ids.present?
    Contact.where(id: contact.id).delete_all if contact&.persisted?
    User.where(id: user.id).delete_all if user&.persisted?
  end

  def action(attrs = {})
    ScheduledAction.create!({ created_by: user.id, contact: contact, action_type: 'execute_webhook',
                              scheduled_for: 1.hour.from_now,
                              payload: { webhook_url: 'https://example.test', webhook_method: 'POST' } }.merge(attrs))
  end

  it 'ignores a queued retry whose expected execution attempt is stale' do
    scheduled_action = action(status: 'failed', retry_count: 2, max_retries: 3, execution_attempt: 2)
    expect(HTTParty).not_to receive(:post)

    described_class.perform_now(scheduled_action.id, 1)

    expect(scheduled_action.reload.status).to eq('failed')
  end

  it 'runs a retry with the current execution attempt and increments it' do
    scheduled_action = action(status: 'failed', retry_count: 1, max_retries: 3, execution_attempt: 4)
    response = Struct.new(:success?, :code, :body).new(true, 200, 'ok')
    expect(HTTParty).to receive(:post).once.and_return(response)
    described_class.perform_now(scheduled_action.id, 4)
    expect(scheduled_action.reload).to have_attributes(status: 'completed', execution_attempt: 5)
  end

  it 'accepts a legacy one argument job without retrying a failed action' do
    scheduled_action = action(status: 'failed', retry_count: 1, max_retries: 3)
    expect(HTTParty).not_to receive(:post)

    described_class.perform_now(scheduled_action.id)

    expect(scheduled_action.reload.status).to eq('failed')
  end

  it 'does not run a legacy one argument job for a scheduled action in the future' do
    scheduled_action = action
    expect(HTTParty).not_to receive(:post)

    described_class.perform_now(scheduled_action.id)

    expect(scheduled_action.reload.status).to eq('scheduled')
  end

  it 'runs a legacy one argument job for a scheduled action that is due' do
    scheduled_action = action
    scheduled_action.update_column(:scheduled_for, 1.minute.ago)
    response = Struct.new(:success?, :code, :body).new(true, 200, 'ok')
    allow(HTTParty).to receive(:post).and_return(response)

    described_class.perform_now(scheduled_action.id)

    expect(scheduled_action.reload.status).to eq('completed')
  end

  it 'marks an executing action older than fifteen minutes failed without retrying it' do
    scheduled_action = action(max_retries: 4)
    scheduled_action.update_columns(status: 'executing', updated_at: 16.minutes.ago)
    expect(HTTParty).not_to receive(:post)

    described_class.perform_now

    expect(scheduled_action.reload).to have_attributes(status: 'failed', retry_count: 4,
                                                       error_message: 'Execução interrompida; a ação pode ter sido enviada. Confira antes de tentar de novo.')
  end

  it 'does not automatically retry a webhook read timeout' do
    scheduled_action = action(max_retries: 3)
    scheduled_action.update_column(:scheduled_for, 1.minute.ago)
    allow(HTTParty).to receive(:post).and_raise(Net::ReadTimeout.new('timed out'))
    expect(ScheduledActionsProcessorJob).not_to receive(:set)

    ScheduledActions::ExecutorService.new(scheduled_action).execute

    expect(scheduled_action.reload).to have_attributes(status: 'failed', retry_count: 3)
    expect(scheduled_action.error_message).to include('a entrega pode ter ocorrido')
  end

  it 'sends only once when two workers race to reserve the same action' do
    scheduled_action = action
    scheduled_action.update_column(:scheduled_for, 1.minute.ago)
    calls = 0
    calls_lock = Mutex.new
    response = Struct.new(:success?, :code, :body).new(true, 200, 'ok')
    allow(HTTParty).to receive(:post) do
      calls_lock.synchronize { calls += 1 }
      sleep 0.05
      response
    end

    threads = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ScheduledActions::ExecutorService.new(ScheduledAction.find(scheduled_action.id)).execute
        end
      end
    end
    threads.each(&:value)

    expect(calls).to eq(1)
    expect(scheduled_action.reload.status).to eq('completed')
  ensure
    ScheduledActionExecutionLog.where(scheduled_action_id: scheduled_action&.id).delete_all
    ScheduledActionNotification.where(scheduled_action_id: scheduled_action&.id).delete_all
    ScheduledAction.where(id: scheduled_action&.id).delete_all
    Contact.where(id: contact&.id).delete_all
    User.where(id: user&.id).delete_all
  end
end
