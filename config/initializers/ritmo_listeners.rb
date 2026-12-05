# C3 acrescentará aqui os listeners de conversa e mensagem.
Rails.application.config.after_initialize do
  if ActiveModel::Type::Boolean.new.cast(ENV.fetch('RITMO_ENABLED', false))
    Wisper.subscribe(Ritmo::ContactEventsListener.new)
    Rails.logger.info 'Rítmo contact listener registered'
  end
end
