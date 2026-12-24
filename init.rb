Redmine::Plugin.register :mcp_redmine do
  name 'MCP Redmine'
  author 'gabera'
  description 'MCP (Model Context Protocol) server inside Redmine: AI assistants (Claude, ChatGPT, Copilot) use the ' \
              'whole REST API through OAuth, with each user\'s own permissions'
  version McpRedmine::VERSION
  url 'https://github.com/gabera/mcp_redmine'
  author_url 'https://github.com/gabera'
  requires_redmine version_or_higher: '6.1.0'

  settings default: {'enabled' => '0', 'response_format' => 'yaml', 'request_instructions' => ''},
           partial: 'settings/mcp_redmine'
end

# File content sent to redmine_upload must not end up in the Redmine log
Rails.application.config.filter_parameters += [:file_content]

# MCP clients that don't send a scope would get only Redmine's public permissions: use the scopes the
# application was registered with instead. Deferred so the controller loads after Redmine configures Doorkeeper.
Rails.application.config.after_initialize do
  # Only the explicitly supported Redmine 7.0 / Doorkeeper 5.8.2 baseline may enable this adapter.
  if Gem.loaded_specs.fetch('doorkeeper').version.to_s == '5.8.2'
    require File.expand_path('lib/mcp_persistent_refresh', __dir__)
    Doorkeeper::OAuth::RefreshTokenRequest.prepend(McpPersistentRefresh)
  end

  Doorkeeper::AuthorizationsController.before_action only: :new do
    next if params[:scope].present?

    application = Doorkeeper::Application.by_uid(params[:client_id].to_s)
    params[:scope] = application.scopes.to_s if application&.name&.start_with?(McpRedmine::APPLICATION_PREFIX)
  end

  # Clients ask for every scope, which makes the authorize URL several KB long: as the login page's back_url it
  # overflows the session cookie when a login plugin (e.g. SSO) keeps back_url in the session. When an MCP
  # application asks for exactly its registered scopes, the scope is left out of back_url and filled in above.
  Doorkeeper::AuthorizationsController.prepend(Module.new do
    def require_login
      return super if User.current.logged? || !request.get?

      application = Doorkeeper::Application.by_uid(params[:client_id].to_s)
      unless application&.name&.start_with?(McpRedmine::APPLICATION_PREFIX) &&
             params[:scope].to_s.split.sort == application.scopes.to_a.sort
        return super
      end

      redirect_to signin_path(back_url: "#{request.path}?#{request.query_parameters.except('scope').to_query}")
      false
    end
  end)
end
