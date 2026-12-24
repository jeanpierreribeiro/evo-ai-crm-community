# frozen_string_literal: true

module Ritmo
  class Client
    include HTTParty

    DEFAULT_API_URL = 'http://evo-ritmo:3004/api/v1/ritmo'
    class HTTPError < StandardError
      attr_reader :code, :retryable

      def initialize(message, code: nil, retryable: true)
        @code = code
        @retryable = retryable
        super(message)
      end
    end

    class ConfigurationError < StandardError; end

    def initialize(api_url: ENV.fetch('RITMO_API_URL', DEFAULT_API_URL),
                   write_key: ENV.fetch('RITMO_WRITE_KEY', nil), admin_api_key: ENV.fetch('RITMO_ADMIN_API_KEY', nil),
                   workspace_id: ENV.fetch('RITMO_WORKSPACE_ID', nil), timeout: 5)
      @api_url = api_url
      @write_key = write_key
      @admin_api_key = admin_api_key
      @workspace_id = workspace_id
      @timeout = timeout
      raise ConfigurationError, 'RITMO_API_URL must use http or https' unless %w[http https].include?(URI(api_url).scheme)
    end

    def identify(payload)
      request(:post, 'public/apps/identify', payload, write_headers)
    end

    def track(payload)
      request(:post, 'public/apps/track', payload, write_headers)
    end

    # Rota de grupo da API pública do Rítmo (`/public/apps/group`): associa ou,
    # com `assigned: false`, desassocia um usuário de um grupo. Mesma chave de
    # escrita dos demais eventos públicos.
    def group(payload)
      request(:post, 'public/apps/group', payload, write_headers)
    end

    def delete_users(user_ids)
      if @admin_api_key.to_s.strip.empty?
        Rails.logger.warn('[Ritmo] delete_users ignored: RITMO_ADMIN_API_KEY is not configured')
        return nil
      end

      raise ConfigurationError, 'RITMO_WORKSPACE_ID is not set' if @workspace_id.to_s.strip.empty?

      request(:delete, 'admin/users', { workspaceId: @workspace_id, userIds: Array(user_ids) },
              { 'authorization' => "Bearer #{@admin_api_key}" })
    end

    private

    def write_headers
      key = @write_key.to_s.strip
      raise ConfigurationError, 'RITMO_WRITE_KEY is not set' if key.empty?

      { 'authorization' => key.start_with?('Basic ') ? key : "Basic #{key}" }
    end

    def request(method, path, payload, auth)
      url = URI.join("#{@api_url.chomp('/')}/", path)
      response = self.class.public_send(method, url,
                                        body: payload.to_json, headers: auth.merge('Content-Type' => 'application/json'),
                                        timeout: @timeout)
      return response.parsed_response if (200..299).cover?(response.code)

      retryable = !(400..499).cover?(response.code) || [408, 429].include?(response.code)
      raise HTTPError.new("Rítmo API error (HTTP #{response.code})", code: response.code, retryable: retryable)
    rescue HTTParty::Error, SocketError, Timeout::Error, SystemCallError, OpenSSL::SSL::SSLError => e
      raise HTTPError, "Rítmo request failed: #{e.class}"
    end
  end
end
