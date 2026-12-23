module ServiceTokenAuthConcern
  extend ActiveSupport::Concern

  private

  def service_token_present?
    service_token_from_header.present?
  end

  def service_token_from_header
    # Check for service token in multiple header formats
    request.headers['X-Service-Token'] ||
      request.headers['HTTP_X_SERVICE_TOKEN'] ||
      request.headers['X-Internal-API-Token'] ||
      request.headers['HTTP_X_INTERNAL_API_TOKEN']
  end

  def authenticate_service_token!
    Rails.logger.info "ServiceToken: Starting service token authentication"
    Rails.logger.info "ServiceToken: Token present? #{service_token_present?}"

    unless service_token_present?
      Rails.logger.warn "ServiceToken: No service token provided"
      render_service_token_unauthorized('Service token required for internal API access')
      return false
    end

    unless valid_service_token?
      Rails.logger.warn "ServiceToken: Invalid service token provided"
      render_service_token_unauthorized('Invalid service token')
      return false
    end

    Rails.logger.info "ServiceToken: Service token validation successful"
    set_service_authenticated_context
    true
  end

  def valid_service_token?
    provided_token = service_token_from_header

    return false if provided_token.blank?

    ritmo_token = ENV['RITMO_CRM_SYNC_TOKEN']
    shared_token = ENV['EVOAI_CRM_API_TOKEN']
    @authenticated_service_name = nil
    ritmo_matches = secure_token_match?(ritmo_token, provided_token)
    shared_matches = secure_token_match?(shared_token, provided_token)

    if ritmo_token.present? && shared_token.present? && secure_token_match?(ritmo_token, shared_token) && shared_matches
      Rails.logger.warn 'ServiceToken: RITMO_CRM_SYNC_TOKEN equals EVOAI_CRM_API_TOKEN; treating credential as shared'
      return true
    end

    # The dedicated Ritmo credential is valid only for the two read endpoints
    # used by its CRM sync. Do not establish the elevated service context for
    # any other route, even when the token itself matches.
    if ritmo_matches
      return false unless ritmo_sync_route_allowed?

      @authenticated_service_name = 'ritmo'
      return true
    end

    shared_matches
  end

  def ritmo_sync_route_allowed?
    request.get? &&
      ((controller_path == 'api/v1/contacts' && action_name == 'index') ||
       (controller_path == 'api/v1/ritmo/contact_companies' && action_name == 'index'))
  end

  def set_service_authenticated_context
    # Set a flag to indicate this is a service-to-service call
    Current.service_authenticated = true
    Current.service_name = @authenticated_service_name
    Current.authentication_method = 'service_token'

    Rails.logger.info "ServiceToken: Set service authentication context"

    # For service-to-service calls, we might not have a specific user context
    # Instead, we operate with elevated privileges for internal operations
  end

  def secure_token_match?(expected_token, provided_token)
    return false if expected_token.blank? || provided_token.blank?

    ActiveSupport::SecurityUtils.secure_compare(expected_token, provided_token)
  end

  def render_service_token_unauthorized(message = 'Unauthorized')
    render json: {
      error: message,
      code: 'SERVICE_TOKEN_UNAUTHORIZED',
      timestamp: Time.current.iso8601
    }, status: :unauthorized
  end

  def service_authenticated?
    Current.service_authenticated == true
  end
end
