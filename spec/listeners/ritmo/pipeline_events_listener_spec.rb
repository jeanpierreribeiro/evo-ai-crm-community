# frozen_string_literal: true

require 'rails_helper'
require 'sidekiq/testing'

RSpec.describe Ritmo::PipelineEventsListener do
  let(:listener) { described_class.new }
  let(:created_at) { Time.utc(2026, 2, 1, 9, 0, 0) }
  let(:updated_at) { Time.utc(2026, 2, 3, 14, 20, 0) }
  let(:pipeline) { instance_double(Pipeline, id: 'pipeline-1', name: 'Vendas') }
  let(:stage) { instance_double(PipelineStage, id: 'stage-2', name: 'Proposta') }
  let(:previous_stage) { instance_double(PipelineStage, id: 'stage-1', name: 'Qualificação') }
  let(:conversation) { instance_double(Conversation, id: 'conversation-1', contact_id: 'contact-9') }

  # Card de lead: o contato vem do próprio item.
  let(:lead_item) do
    instance_double(
      PipelineItem,
      id: 'item-1',
      contact_id: 'contact-9',
      conversation_id: nil,
      conversation: nil,
      pipeline: pipeline,
      pipeline_id: 'pipeline-1',
      pipeline_stage: stage,
      pipeline_stage_id: 'stage-2',
      created_at: created_at,
      updated_at: updated_at
    )
  end

  # Card de conversa: `contact_id` nulo, contato vem da conversa.
  let(:deal_item) do
    instance_double(
      PipelineItem,
      id: 'item-2',
      contact_id: nil,
      conversation_id: 'conversation-1',
      conversation: conversation,
      pipeline: pipeline,
      pipeline_id: 'pipeline-1',
      pipeline_stage: stage,
      pipeline_stage_id: 'stage-2',
      created_at: created_at,
      updated_at: updated_at
    )
  end

  let(:orphan_item) do
    instance_double(
      PipelineItem,
      id: 'item-3',
      contact_id: nil,
      conversation_id: nil,
      conversation: nil
    )
  end

  before do
    Sidekiq::Testing.fake!
    Ritmo::PublishEventWorker.clear
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('RITMO_ENABLED', false).and_return('true')
    allow(PipelineStage).to receive(:find_by).and_call_original
    allow(PipelineStage).to receive(:find_by).with(id: 'stage-1').and_return(previous_stage)
  end

  after { Ritmo::PublishEventWorker.clear }

  def job_args
    Ritmo::PublishEventWorker.jobs.map { |job| job['args'] }
  end

  it 'does not enqueue while the integration gate is off' do
    allow(ENV).to receive(:fetch).with('RITMO_ENABLED', false).and_return('false')

    listener.pipeline_item_created(data: { pipeline_item: lead_item })
    listener.pipeline_item_updated(data: { pipeline_item: lead_item,
                                           changed_attributes: { 'pipeline_stage_id' => %w[stage-1 stage-2] } })
    listener.pipeline_item_deleted(data: { pipeline_item: lead_item })

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
  end

  describe '#pipeline_item_created' do
    it 'tracks creation with the pipeline, the stage and the CRM contact as user' do
      listener.pipeline_item_created(data: { pipeline_item: lead_item })

      kind, payload = job_args.first
      expect(kind).to eq('track')
      expect(payload).to include(
        'userId' => 'crm:contact-9',
        'event' => 'PIPELINE_ITEM_CREATED',
        'timestamp' => '2026-02-01T09:00:00Z',
        'properties' => {
          'pipelineItemId' => 'item-1',
          'pipelineId' => 'pipeline-1',
          'pipelineName' => 'Vendas',
          'stageId' => 'stage-2',
          'stageName' => 'Proposta'
        }
      )
      expect(payload['properties']).not_to include('conversationId', 'previousStageId', 'previousStageName')
      expect(payload['messageId']).to match(/\A[0-9a-f-]{36}\z/)
    end

    it 'resolves the contact of a conversation card and sends its conversationId' do
      listener.pipeline_item_created(data: { pipeline_item: deal_item })

      _, payload = job_args.first
      expect(payload['userId']).to eq('crm:contact-9')
      expect(payload['properties']).to include(
        'pipelineItemId' => 'item-2',
        'conversationId' => 'conversation-1'
      )
      expect(payload['properties']).not_to have_key('previousStageId')
    end

    it 'keeps the messageId stable so a republished event does not duplicate in Rítmo' do
      2.times { listener.pipeline_item_created(data: { pipeline_item: lead_item }) }

      message_ids = job_args.map { |args| args.last['messageId'] }
      expect(message_ids.uniq.size).to eq(1)
    end
  end

  describe '#pipeline_item_updated' do
    it 'tracks the stage change with the previous stage' do
      listener.pipeline_item_updated(
        data: { pipeline_item: lead_item, changed_attributes: { 'pipeline_stage_id' => %w[stage-1 stage-2] } }
      )

      kind, payload = job_args.first
      expect(kind).to eq('track')
      expect(payload).to include(
        'userId' => 'crm:contact-9',
        'event' => 'PIPELINE_STAGE_CHANGED',
        'timestamp' => '2026-02-03T14:20:00Z',
        'properties' => {
          'pipelineItemId' => 'item-1',
          'pipelineId' => 'pipeline-1',
          'pipelineName' => 'Vendas',
          'stageId' => 'stage-2',
          'stageName' => 'Proposta',
          'previousStageId' => 'stage-1',
          'previousStageName' => 'Qualificação'
        }
      )
      expect(payload['properties']).not_to have_key('conversationId')
    end

    it 'keeps only the ids when the previous stage no longer exists' do
      allow(PipelineStage).to receive(:find_by).with(id: 'stage-0').and_return(nil)

      listener.pipeline_item_updated(
        data: { pipeline_item: lead_item, changed_attributes: { 'pipeline_stage_id' => %w[stage-0 stage-2] } }
      )

      properties = job_args.first.last['properties']
      expect(properties).to include('previousStageId' => 'stage-0')
      expect(properties).not_to have_key('previousStageName')
    end

    it 'ignores updates that are not a stage change' do
      listener.pipeline_item_updated(
        data: { pipeline_item: lead_item, changed_attributes: { 'custom_fields' => [{}, { 'a' => 1 }] } }
      )

      expect(Ritmo::PublishEventWorker.jobs).to be_empty
    end

    it 'ignores updates without changed_attributes' do
      listener.pipeline_item_updated(data: { pipeline_item: lead_item })

      expect(Ritmo::PublishEventWorker.jobs).to be_empty
    end
  end

  describe '#pipeline_item_deleted' do
    it 'tracks the removal with the stage the item was in' do
      listener.pipeline_item_deleted(data: { pipeline_item: lead_item })

      kind, payload = job_args.first
      expect(kind).to eq('track')
      expect(payload).to include(
        'userId' => 'crm:contact-9',
        'event' => 'PIPELINE_ITEM_DELETED',
        'timestamp' => '2026-02-03T14:20:00Z',
        'properties' => {
          'pipelineItemId' => 'item-1',
          'pipelineId' => 'pipeline-1',
          'pipelineName' => 'Vendas',
          'stageId' => 'stage-2',
          'stageName' => 'Proposta'
        }
      )
    end
  end

  it 'skips items without a contact and logs it in debug' do
    logged = []
    allow(Rails.logger).to receive(:debug) { |&block| logged << block.call }

    listener.pipeline_item_created(data: { pipeline_item: orphan_item })
    listener.pipeline_item_updated(data: { pipeline_item: orphan_item,
                                           changed_attributes: { 'pipeline_stage_id' => %w[stage-1 stage-2] } })
    listener.pipeline_item_deleted(data: { pipeline_item: orphan_item })

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
    expect(logged.join).to match(/item-3 has no contact/)
  end

  it 'ignores Events::Base envelopes that also reach global Wisper' do
    envelope = Events::Base.new('pipeline_item.created', Time.zone.now, { pipeline_item: lead_item })

    listener.pipeline_item_created(envelope)

    expect(Ritmo::PublishEventWorker.jobs).to be_empty
  end

  it 'logs and swallows failures instead of breaking the model callback' do
    allow(Ritmo::PublishEventWorker).to receive(:perform_async).and_raise(StandardError, 'boom')
    expect(Rails.logger).to receive(:error).with(/PIPELINE_ITEM_CREATED failed: StandardError: boom/)

    expect(listener.pipeline_item_created(data: { pipeline_item: lead_item })).to be_nil
  end
end
