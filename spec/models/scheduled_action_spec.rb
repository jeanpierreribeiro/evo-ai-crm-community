# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ScheduledAction do
  let(:user) { User.create!(name: 'Scheduled action owner', email: "owner-#{SecureRandom.hex(4)}@example.com") }
  let(:contact) { Contact.create!(name: 'Scheduled action contact') }

  def build_action(attributes = {})
    ScheduledAction.create!({ created_by: user.id, contact: contact, action_type: 'execute_webhook',
                              scheduled_for: 2.days.from_now, payload: { webhook_url: 'https://example.test' } }.merge(attributes))
  end

  it 'creates only the next future recurring occurrence and copies its execution link' do
    action = build_action(recurrence_type: 'daily', process_run_id: 'run-1', process_run_step_id: 'step-1',
                          notify_user_id: user.id)
    action.update_columns(status: 'completed', scheduled_for: 3.days.ago)

    next_action = action.create_next_occurrence

    expect(next_action.scheduled_for).to be > Time.current
    expect(next_action).to have_attributes(process_run_id: 'run-1', process_run_step_id: 'step-1',
                                           notify_user_id: user.id, contact_id: contact.id)
    expect(ScheduledAction.where(process_run_id: 'run-1').count).to eq(2)
  end

  it 'keeps a delivered action completed if creating its next occurrence raises' do
    action = build_action(recurrence_type: 'daily')
    action.update_columns(scheduled_for: 1.minute.ago)
    service = ScheduledActions::ExecutorService.new(action)
    allow(service).to receive(:execute_action).and_return(success: true, data: {})
    allow(action).to receive(:create_next_occurrence).and_raise('post delivery failure')

    expect(service.execute).to be(true)
    expect(action.reload.status).to eq('completed')
  end
end
