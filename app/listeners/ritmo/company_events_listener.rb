# frozen_string_literal: true

module Ritmo
  # Vínculo pessoa ↔ empresa (`contact_companies`) vira `group` no Rítmo
  # (contrato da fase 4, onda 2, seção 4): a empresa do CRM é o grupo do
  # contato, com `groupId = "crm-company:<company_contact_id>"` e o contato como
  # usuário do Rítmo (`userId = "crm:<contact_id>"`).
  #
  # Criação: `{ groupId, userId, traits: { name, crmCompanyId } }`.
  #
  # Remoção: a ingestão `/group` do Rítmo não tem um "delete": a saída é o mesmo
  # evento com `assigned: false` (`packages/backend-lib/src/apps/group.ts` —
  # `splitGroupEvents` usa `data.assigned ?? true` e grava a desassociação em
  # `group_user_assignments`/`user_group_assignments`, respeitada por
  # `getUsersForGroup`/`getGroupsForUser`). Não usamos `traits: { removed: true }`
  # (a alternativa citada no contrato) porque o Rítmo trata `traits` só como
  # atributos do grupo. Na remoção não vão traits: os atributos da empresa
  # continuam valendo para os demais contatos vinculados a ela.
  #
  # Gate, worker e formato do evento são os mesmos das demais tarefas do Rítmo
  # (`RITMO_ENABLED`, `Ritmo::PublishEventWorker` e `Ritmo::EventId`).
  class CompanyEventsListener
    def contact_company_created(data)
      group(data, :contact_company_created, assigned: true)
    end

    def contact_company_deleted(data)
      group(data, :contact_company_deleted, assigned: false)
    end

    private

    def group(data, event_name, assigned:)
      return if data.respond_to?(:data)

      event = unpack(data)
      ids = link_ids(event)
      return if ids.nil? || !enabled?

      payload = payload_for(event, ids, assigned)
      enqueue(payload, seed_for(event, ids, assigned))
    rescue StandardError => e
      log_failure(event_name, e)
    end

    def unpack(data)
      data[:data] || data
    end

    def link_ids(event)
      link = event[:contact_company]
      contact_id = event[:contact_id] || link&.contact_id
      company_id = event[:company_id] || link&.company_id
      return nil if contact_id.blank? || company_id.blank?

      { contact_id: contact_id, company_id: company_id }
    end

    def group_id(company_id)
      "crm-company:#{company_id}"
    end

    def payload_for(event, ids, assigned)
      payload = {
        groupId: group_id(ids[:company_id]),
        userId: "crm:#{ids[:contact_id]}",
        assigned: assigned
      }
      traits = traits_for(event, ids[:company_id]) if assigned
      payload[:traits] = traits if traits
      payload
    end

    # Atributos do grupo: o Rítmo os grava como `identify` do próprio grupo.
    def traits_for(event, company_id)
      company = event[:company] || Contact.find_by(id: company_id)
      return nil unless company

      { name: company.name, crmCompanyId: company.id }
    end

    # Semente determinística: o mesmo vínculo (e o mesmo sentido) gera sempre o
    # mesmo `messageId`, então retry do Sidekiq ou evento republicado não
    # duplica a associação no Rítmo.
    def seed_for(event, ids, assigned)
      link_id = event[:contact_company]&.id || "#{ids[:contact_id]}:#{ids[:company_id]}"
      "#{link_id}:#{assigned ? 'assigned' : 'unassigned'}"
    end

    def enqueue(payload, seed)
      payload[:messageId] = Ritmo::EventId.uuid_v5(seed)
      Ritmo::PublishEventWorker.perform_async('group', JSON.parse(payload.to_json))
    end

    def enabled?
      ActiveModel::Type::Boolean.new.cast(ENV.fetch('RITMO_ENABLED', false))
    end

    def log_failure(handler, error)
      Rails.logger.error("[Ritmo] CompanyEventsListener##{handler} failed: #{error.class}: #{error.message}")
      Sentry.capture_exception(error) if defined?(Sentry)
      nil
    end
  end
end
