# frozen_string_literal: true

require 'digest'

module Ritmo
  # UUID v5 determinístico a partir de uma semente textual.
  #
  # É o `messageId` que o Rítmo usa como chave de idempotência: a mesma semente
  # (registro + evento + horário) gera sempre o mesmo id, então repetir o envio
  # (retry do Sidekiq, evento republicado) não duplica o evento no Rítmo.
  module EventId
    UUID_NAMESPACE = '6ba7b810-9dad-11d1-80b4-00c04fd430c8'

    module_function

    def uuid_v5(seed)
      namespace = [UUID_NAMESPACE.delete('-')].pack('H*')
      bytes = Digest::SHA1.digest(namespace + seed.to_s)[0, 16].bytes
      bytes[6] = (bytes[6] & 0x0f) | 0x50
      bytes[8] = (bytes[8] & 0x3f) | 0x80
      hex = bytes.pack('C*').unpack1('H*')
      [hex[0, 8], hex[8, 4], hex[12, 4], hex[16, 4], hex[20, 12]].join('-')
    end
  end
end
