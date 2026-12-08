# frozen_string_literal: true

module Ritmo
  # Item do funil vira `track` no Rítmo (fase 4, onda 2, contrato §5), sempre
  # com `userId = "crm:<contact_id>"`:
  #
  # - item criado              -> `PIPELINE_ITEM_CREATED`;
  # - `pipeline_stage_id` mudou -> `PIPELINE_STAGE_CHANGED`;
  # - item removido            -> `PIPELINE_ITEM_DELETED`.
  #
  # O `pipeline_item_updated` do model (app/models/pipeline_item.rb
  # #publish_pipeline_item_updated) publica TODA mudança do item em
  # `changed_attributes`; só a mudança de `pipeline_stage_id` vira evento, o
  # resto é ignorado. O `:pipeline_stage_updated` (broadcast do evo-flow) não é
  # consumido aqui: ele também dispara na criação, com a etapa inicial, e o
  # contrato pede a etapa anterior só na mudança de etapa.
  #
  # Item sem contato é ignorado: o `contact` do model resolve o contato da
  # conversa nos cards que vieram de conversa (`contact_id` nulo), então só
  # sobra mesmo sem contato o card órfão.
  #
  # As propriedades são enxutas e sem PII: ids e nomes de pipeline e etapas e o
  # id da conversa, quando houver.
  #
  # Gate, worker e formato do evento são os mesmos da C2 (`RITMO_ENABLED`,
  # `Ritmo::PublishEventWorker` e `Ritmo::EventId`).
  class PipelineEventsListener
    CREATED = 'PIPELINE_ITEM_CREATED'
    STAGE_CHANGED = 'PIPELINE_STAGE_CHANGED'
    DELETED = 'PIPELINE_ITEM_DELETED'

    def pipeline_item_created(data)
      track(data, CREATED)
    end

    def pipeline_item_updated(data)
      track(data, STAGE_CHANGED)
    end

    def pipeline_item_deleted(data)
      track(data, DELETED)
    end

    private

    def track(data, ritmo_event)
      return if data.respond_to?(:data)

      event_data = unpack(data)
      pipeline_item = event_data[:pipeline_item]
      return log_missing_item(ritmo_event) unless pipeline_item
      return unless enabled?

      stage_change = stage_change_for(event_data)
      return if ritmo_event == STAGE_CHANGED && stage_change.nil?

      contact_id = contact_id_for(pipeline_item)
      return log_missing_contact(ritmo_event, pipeline_item) if contact_id.blank?

      occurred_at = occurred_at_for(pipeline_item, ritmo_event)
      enqueue(ritmo_event, contact_id, properties_for(pipeline_item, stage_change), occurred_at)
    rescue StandardError => e
      log_failure(ritmo_event, e)
    end

    def unpack(data)
      data[:data] || data
    end

    # `changed_attributes` do model é `previous_changes`: `{ 'pipeline_stage_id' => [antiga, nova] }`.
    def stage_change_for(event_data)
      changed_attributes = event_data[:changed_attributes]
      return nil unless changed_attributes.respond_to?(:[])

      previous_stage_id, stage_id = changed_attributes['pipeline_stage_id'] ||
                                    changed_attributes[:pipeline_stage_id]
      return nil if stage_id.blank?

      [previous_stage_id, stage_id]
    end

    # O model sobrescreve `contact` para cair no contato da conversa quando o
    # card é de conversa; aqui basta o id, sem carregar o contato.
    def contact_id_for(pipeline_item)
      pipeline_item.contact_id.presence || pipeline_item.conversation&.contact_id
    end

    def occurred_at_for(pipeline_item, ritmo_event)
      return pipeline_item.created_at if ritmo_event == CREATED

      pipeline_item.updated_at || pipeline_item.created_at || Time.zone.now
    end

    def properties_for(pipeline_item, stage_change)
      pipeline = pipeline_item.pipeline
      stage = pipeline_item.pipeline_stage

      {
        pipelineItemId: pipeline_item.id,
        pipelineId: pipeline_item.pipeline_id || pipeline&.id,
        pipelineName: pipeline&.name,
        stageId: stage&.id || pipeline_item.pipeline_stage_id,
        stageName: stage&.name,
        conversationId: pipeline_item.conversation_id
      }.merge(previous_stage_properties(stage_change)).compact
    end

    def previous_stage_properties(stage_change)
      return {} unless stage_change

      previous_stage_id, = stage_change
      return {} if previous_stage_id.blank?

      {
        previousStageId: previous_stage_id,
        previousStageName: PipelineStage.find_by(id: previous_stage_id)&.name
      }
    end

    def enqueue(ritmo_event, contact_id, properties, occurred_at)
      payload = {
        userId: "crm:#{contact_id}",
        event: ritmo_event,
        properties: properties,
        timestamp: occurred_at&.utc&.iso8601,
        messageId: message_id_for(properties, ritmo_event, occurred_at)
      }.compact
      Ritmo::PublishEventWorker.perform_async('track', JSON.parse(payload.to_json))
    end

    # Semente estável (item + evento + etapa + horário): retry do Sidekiq ou
    # evento republicado não duplica no Rítmo; a etapa entra na semente para
    # duas mudanças de etapa no mesmo segundo não colidirem.
    def message_id_for(properties, ritmo_event, occurred_at)
      seed = [properties[:pipelineItemId], ritmo_event, properties[:stageId], occurred_at&.to_i].join(':')
      Ritmo::EventId.uuid_v5(seed)
    end

    def enabled?
      ActiveModel::Type::Boolean.new.cast(ENV.fetch('RITMO_ENABLED', false))
    end

    def log_missing_item(ritmo_event)
      Rails.logger.error("[Ritmo] PipelineEventsListener##{ritmo_event}: pipeline_item is nil")
      nil
    end

    def log_missing_contact(ritmo_event, pipeline_item)
      Rails.logger.debug do
        "[Ritmo] PipelineEventsListener##{ritmo_event}: pipeline_item #{pipeline_item.id} has no contact, skipped"
      end
      nil
    end

    def log_failure(ritmo_event, error)
      Rails.logger.error("[Ritmo] PipelineEventsListener##{ritmo_event} failed: #{error.class}: #{error.message}")
      Sentry.capture_exception(error) if defined?(Sentry)
      nil
    end
  end
end
