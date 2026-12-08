# Listeners do Rítmo no Wisper global: contatos (C2), conversa e mensagem (C3),
# vínculo com empresa (E1c) e funil (E2c), fase 4.
# Mesmo gate para todos: sem RITMO_ENABLED verdadeiro, nada é assinado.
Rails.application.config.after_initialize do
  if ActiveModel::Type::Boolean.new.cast(ENV.fetch('RITMO_ENABLED', false))
    Wisper.subscribe(Ritmo::ContactEventsListener.new)
    Wisper.subscribe(Ritmo::ConversationEventsListener.new)
    Wisper.subscribe(Ritmo::MessageEventsListener.new)
    Wisper.subscribe(Ritmo::CompanyEventsListener.new)
    Wisper.subscribe(Ritmo::PipelineEventsListener.new)
    Rails.logger.info 'Rítmo listeners registered (contact, conversation, message, company, pipeline)'
  end
end
