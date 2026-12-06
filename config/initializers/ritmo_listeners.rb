# Listeners do Rítmo no Wisper global: contatos (C2), conversa e mensagem (C3).
# Mesmo gate para todos: sem RITMO_ENABLED verdadeiro, nada é assinado.
Rails.application.config.after_initialize do
  if ActiveModel::Type::Boolean.new.cast(ENV.fetch('RITMO_ENABLED', false))
    Wisper.subscribe(Ritmo::ContactEventsListener.new)
    Wisper.subscribe(Ritmo::ConversationEventsListener.new)
    Wisper.subscribe(Ritmo::MessageEventsListener.new)
    Rails.logger.info 'Rítmo listeners registered (contact, conversation, message)'
  end
end
