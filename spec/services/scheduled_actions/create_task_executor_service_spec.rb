# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ScheduledActions::ExecutorService, 'create_task' do
  let(:user) { User.create!(name: 'Task creator', email: "task-creator-#{SecureRandom.hex(4)}@example.com") }
  let(:contact) { Contact.create!(name: 'Task contact') }

  def create_item(contact:, conversation: nil)
    pipeline = Pipeline.create!(name: "Task pipeline #{SecureRandom.hex(4)}", pipeline_type: 'sales', created_by: user)
    stage = PipelineStage.create!(pipeline: pipeline, name: 'Lead', position: 1)
    PipelineItem.create!(pipeline: pipeline, pipeline_stage: stage, contact: conversation ? nil : contact,
                         conversation: conversation)
  end

  def scheduled_task(payload)
    action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'create_task',
                                     scheduled_for: 1.hour.from_now, payload: payload)
    action.update_column(:scheduled_for, 1.minute.ago)
    service = described_class.new(action)
    service.send(:reserve_execution, nil)
    service.send(:execute_create_task)
  end

  it 'fails clearly when there is no active business' do
    result = scheduled_task(task_title: 'Call')

    expect(result).to include(success: false, error: 'No active business exists for this contact')
  end

  it 'creates a PipelineTask when the contact has exactly one active business' do
    item = create_item(contact: contact)

    expect { @result = scheduled_task(task_title: 'Call', task_description: 'Follow up') }
      .to change(PipelineTask, :count).by(1)
    expect(@result[:success]).to be(true)
    expect(PipelineTask.last).to have_attributes(pipeline_item_id: item.id, created_by_id: user.id, title: 'Call')
  end

  it 'requires an explicit business when a contact has two active businesses' do
    create_item(contact: contact)
    create_item(contact: contact)

    expect(scheduled_task(task_title: 'Call')).to include(success: false, error: 'More than one active business exists; choose one')
  end

  it 'finds an active business linked through a conversation' do
    inbox = Inbox.create!(name: "Task inbox #{SecureRandom.hex(4)}",
                          channel: Channel::WebWidget.create!(website_url: 'https://tasks.example.test'))
    contact_inbox = ContactInbox.create!(inbox: inbox, contact: contact, source_id: "task-#{SecureRandom.hex(4)}")
    conversation = Conversation.create!(inbox: inbox, contact: contact, contact_inbox: contact_inbox)
    item = create_item(contact: contact, conversation: conversation)

    expect(scheduled_task(task_title: 'Call')).to include(success: true)
    expect(PipelineTask.last.pipeline_item_id).to eq(item.id)
  end

  it 'does not use a private pipeline belonging to another user, with or without an explicit id' do
    owner = User.create!(name: 'Other owner', email: "owner-#{SecureRandom.hex(4)}@example.com")
    pipeline = Pipeline.create!(name: SecureRandom.uuid, pipeline_type: 'sales', created_by: owner, visibility: :private)
    stage = PipelineStage.create!(pipeline: pipeline, name: 'Lead', position: 1)
    item = PipelineItem.create!(pipeline: pipeline, pipeline_stage: stage, contact: contact)

    expect { scheduled_task(task_title: 'Call', pipeline_item_id: item.id) }.not_to change(PipelineTask, :count)
    expect { scheduled_task(task_title: 'Call') }.not_to change(PipelineTask, :count)
  end

  it 'does not create a task when access is revoked after scheduling' do
    item = create_item(contact: contact)
    action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'create_task',
                                     scheduled_for: 1.hour.from_now, payload: { task_title: 'Call', pipeline_item_id: item.id })
    item.pipeline.update!(visibility: :private, created_by: User.create!(name: 'Other', email: "other-#{SecureRandom.hex(4)}@example.com"))
    action.update_column(:scheduled_for, 1.minute.ago)
    expect { described_class.new(action).execute }.not_to change(PipelineTask, :count)
    expect(action.reload.status).to eq('failed')
  end

  it 'does not create a task after the reservation is swept' do
    item = create_item(contact: contact)
    action = ScheduledAction.create!(created_by: user.id, contact: contact, action_type: 'create_task',
                                     scheduled_for: 1.hour.from_now, payload: { task_title: 'Call', pipeline_item_id: item.id })
    action.update_column(:scheduled_for, 1.minute.ago)
    service = described_class.new(action)
    allow(service).to receive(:resolve_task_pipeline_item).and_wrap_original do |original|
      result = original.call
      action.update_columns(status: 'failed')
      result
    end
    expect { service.execute }.not_to change(PipelineTask, :count)
  end
end
