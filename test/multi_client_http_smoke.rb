# frozen_string_literal: true
# SPDX-License-Identifier: Apache-2.0
# Run only against the disposable CI database with the native Rails stack.
raise 'Disposable test instance required' unless Rails.env.test? && ENV['MCP_DISPOSABLE_CI'] == 'yes'
require 'json'

def must(value, message)
  raise message unless value
end

def json(session)
  if session.response.media_type == 'text/event-stream' || session.response.body.start_with?('event:')
    messages = session.response.body.lines.filter_map { |line| JSON.parse(line.delete_prefix('data: ')) if line.start_with?('data: ') }
    messages.find { |message| message['id'] == 1 } || raise('MCP response missing from event stream')
  else
    JSON.parse(session.response.body)
  end
end

def rpc(session, method, token = nil, params = {}, path = '/mcp')
  headers = {'CONTENT_TYPE' => 'application/json', 'ACCEPT' => 'application/json, text/event-stream'}
  headers['Authorization'] = "Bearer #{token}" if token
  session.post(path, params: {jsonrpc: '2.0', id: 1, method: method, params: params}.to_json, headers: headers)
end

def session
  ActionDispatch::Integration::Session.new(Rails.application).tap { |s| s.host!('localhost'); s.https! }
end

def new_public_application(s, name)
  s.post('/mcp/register', params: {client_name: name, redirect_uris: ["https://example.test/#{name}"],
                                  token_endpoint_auth_method: 'none'}.to_json,
         headers: {'CONTENT_TYPE' => 'application/json', 'ACCEPT' => 'application/json'})
  must(s.response.status == 201, "DCR failed: HTTP #{s.response.status}")
  data = json(s)
  must(data['token_endpoint_auth_method'] == 'none', 'Public auth mode changed')
  Doorkeeper::Application.by_uid(data.fetch('client_id'))
end

Setting.rest_api_enabled = '1'
Setting.plugin_mcp_redmine = {'enabled' => '1', 'response_format' => 'json', 'request_instructions' => ''}
owner = User.active.where(admin: true).first || raise('Fixture admin missing')
scope = Doorkeeper::OAuth::Scopes.from_string(McpRedmine.scopes.join(' '))
a, b = session, session
rpc(a, 'initialize')
must(a.response.status == 401, "Anonymous initialize: HTTP #{a.response.status}")
must(a.response.headers['WWW-Authenticate'].include?('resource_metadata'), 'Discovery challenge missing')
a.get('/.well-known/oauth-authorization-server')
must(a.response.status == 200, 'OAuth metadata unavailable')
must(json(a).fetch('token_endpoint_auth_methods_supported').sort == %w[client_secret_basic client_secret_post none], 'Token authentication advertisement mismatch')

apps = [new_public_application(a, 'fixture-a'), new_public_application(b, 'fixture-b')]
must(apps[0].id != apps[1].id, 'Registrations shared a client ID')
tokens = apps.map do |app|
  Doorkeeper::AccessToken.create_for(application: app, resource_owner: owner.id, scopes: scope,
                                    expires_in: 7200, use_refresh_token: true)
end
raw = tokens.map(&:plaintext_token)
must(raw.uniq.length == 2, 'Access tokens are not independent')
tool_sets = [a,b].zip(raw).map do |s,t|
  rpc(s, 'initialize', t, {protocolVersion: '2025-11-25', capabilities: {}, clientInfo: {name: 'fixture', version: '1'}})
  must(s.response.status == 200 && json(s).dig('result','protocolVersion') == '2025-11-25', "Initialize failed: HTTP #{s.response.status}")
  rpc(s, 'tools/list', t)
  must(s.response.status == 200, 'Tool discovery failed')
  names = json(s).dig('result','tools').map { |x| x.fetch('name') }.sort
  rpc(s, 'tools/call', t, {name: 'redmine_request', arguments: {path: '/projects.json', params: {limit: 1}}})
  must(s.response.status == 200, 'MCP read call failed')
  text = json(s).dig('result','content',0,'text')
  result = JSON.parse(text.lines[1...-1].join)
  must(result.fetch('status_code') == 200 && result.dig('body','projects').is_a?(Array), 'Native API read failed')
  names
end
must(tool_sets[0] == tool_sets[1] && tool_sets[0].include?('redmine_write'), 'Client tool sets differ')
tokens[0].revoke
rpc(a, 'tools/list', raw[0])
must(a.response.status == 401, 'Revoked client retained access')
rpc(b, 'tools/list', raw[1])
must(b.response.status == 200, 'Revocation affected another client')
puts "PASS: independent DCR, authenticated MCP initialize/list/API reads, identical tools and separate revocation"

# Explicit trusted-client discovery leaves the public registration path unchanged.
a.get('/.well-known/oauth-protected-resource/mcp/admin')
must(a.response.status == 200 && json(a).fetch('scopes_supported').include?('admin'), 'Admin resource discovery missing scope')
a.get('/.well-known/oauth-authorization-server/mcp-admin')
must(a.response.status == 200 && json(a).fetch('scopes_supported').include?('admin'), 'Admin issuer discovery missing scope')
must(!json(a).key?('registration_endpoint'), 'Admin issuer advertises public DCR')
a.get('/.well-known/oauth-authorization-server')
must(!json(a).fetch('scopes_supported').include?('admin'), 'Public discovery advertised admin')
must(!apps[1].scopes.to_a.include?('admin'), 'DCR granted admin')
rpc(a, 'initialize', nil, {}, '/mcp/admin')
must(a.response.status == 401 && a.response.headers['WWW-Authenticate'].include?('/mcp/admin'), 'Admin challenge missing')
rpc(b, 'tools/list', raw[1], {}, '/mcp/admin')
must(b.response.status == 403, 'Public token reached admin route')
admin_scopes = Doorkeeper::OAuth::Scopes.from_string((McpRedmine.scopes + ['admin']).join(' '))
admin_app = Doorkeeper::Application.create!(name: 'MCP: fixture trusted admin', redirect_uri: 'https://example.test/admin',
                                           scopes: admin_scopes.to_s, confidential: true)
admin_token = Doorkeeper::AccessToken.create_for(application: admin_app, resource_owner: owner.id,
                                                scopes: admin_scopes, expires_in: 7200, use_refresh_token: true)
admin_raw = admin_token.plaintext_token
rpc(a, 'tools/list', admin_raw, {}, '/mcp/admin')
must(a.response.status == 200, "Trusted admin initialization failed: HTTP #{a.response.status}")
project = Project.create!(name: 'Future private fixture', identifier: 'mcp-admin-future-fixture', is_public: false)
rpc(a, 'tools/call', admin_raw, {name: 'redmine_request', arguments: {path: "/projects/#{project.id}.json"}}, '/mcp/admin')
result = JSON.parse(json(a).dig('result','content',0,'text').lines[1...-1].join)
must(result.fetch('status_code') == 200, 'Trusted admin cannot read newly created private project')
admin_token.revoke
rpc(a, 'tools/list', admin_raw, {}, '/mcp/admin')
must(a.response.status == 401, 'Revoked admin retained access')
puts 'PASS: segregated admin discovery, DCR denied, trusted native administrator can access future private project, revocation enforced'
