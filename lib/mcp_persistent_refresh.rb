# frozen_string_literal: true
# SPDX-License-Identifier: Apache-2.0
#
# Opt-in only for an administrator-provisioned confidential application whose
# name starts "MCP: Persistent ". DCR in this plugin creates public clients so
# it cannot inadvertently enable this behavior. Other clients are untouched.
# Adapter is version-gated to the independently reviewed Doorkeeper 5.8.2 API.
module McpPersistentRefresh
  PREFIX = 'MCP: Persistent '
  ADMIN_PREFIX = 'MCP: Persistent Admin '
  LIFETIME = 30.days

  private

  def persistent_mcp_client?
    client && client.confidential? && client.name.start_with?(PREFIX)
  end

  def validate_token
    return false unless super
    return true unless persistent_mcp_client?

    persistent_refresh_valid?
  end

  def validate_scope
    return false unless super
    return true unless persistent_mcp_client?

    # A persistent refresh represents one grant with fixed scopes. Refuse a
    # narrowed refresh rather than modifying the long-lived grant's authority.
    @original_scopes.blank? || @original_scopes.to_s.split.sort == refresh_token.scopes.to_a.sort
  end

  def persistent_refresh_valid?
    refresh_token && refresh_token.application_id == client.id &&
      !refresh_token.revoked? && refresh_token.created_at >= LIFETIME.ago &&
      (!refresh_token.respond_to?(:previous_refresh_token) || refresh_token.previous_refresh_token.blank?) &&
      authorized_refresh_scopes?(client) &&
      (refresh_token.scopes.to_a - client.scopes.to_a).empty? &&
      @refresh_token_parameter.present? &&
      User.active.exists?(id: refresh_token.resource_owner_id)
  end

  def authorized_refresh_scopes?(application)
    granted = refresh_token.scopes.to_a
    requested_admin = granted.include?('admin')
    return false if requested_admin && !(application.name.start_with?(ADMIN_PREFIX) &&
      User.active.where(id: refresh_token.resource_owner_id, admin: true).exists?)

    (granted - (McpRedmine.scopes + ['admin'])).empty?
  end

  def before_successful_response
    return super unless persistent_mcp_client?

    # Native Doorkeeper validation has already checked the credentials, client
    # binding, refresh lookup and scope. Revalidate under the grant row lock.
    refresh_token.transaction do
      refresh_token.lock!
      current_client = Doorkeeper.config.application_model.uncached do
        Doorkeeper.config.application_model.by_uid_and_secret(credentials.uid, credentials.secret)
      end
      unless current_client && current_client.id == client.id && current_client.confidential? &&
             current_client.name.start_with?(PREFIX) && persistent_refresh_valid? &&
             authorized_refresh_scopes?(current_client) &&
             (refresh_token.scopes.to_a - current_client.scopes.to_a).empty?
        raise Doorkeeper::Errors::InvalidGrantReuse
      end

      # The existing row remains the only grant; native revocation still revokes
      # both credentials. The old access token is invalid as soon as this commits.
      refresh_token.created_at = Time.current
      refresh_token.send(:generate_token)
      refresh_token.save!
      @access_token = refresh_token
      # Redmine hashes stored tokens. Echo only the already validated request
      # secret in the response, never persisting or logging the plaintext.
      raw_refresh = @refresh_token_parameter
      @access_token.define_singleton_method(:plaintext_refresh_token) { raw_refresh }
    end
    Doorkeeper::OAuth::BaseRequest.instance_method(:before_successful_response).bind_call(self)
  end
end
