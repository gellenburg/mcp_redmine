# frozen_string_literal: true
# SPDX-License-Identifier: Apache-2.0
# Run only in a disposable Redmine TEST environment:
# RAILS_ENV=test bundle exec rails runner plugins/mcp_redmine/test/persistent_refresh_smoke.rb
raise 'Disposable test instance required' unless Rails.env.test?
raise 'Unsupported Doorkeeper build' unless Gem.loaded_specs.fetch('doorkeeper').version.to_s == '5.8.2'
raise 'Adapter missing' unless Doorkeeper::OAuth::RefreshTokenRequest.ancestors.include?(McpPersistentRefresh)
owner = User.active.where(admin: true).first || raise('Load a disposable test admin fixture')
scopes = Doorkeeper::OAuth::Scopes.from_string(McpRedmine.scopes.join(' '))
def must(value, message)
  raise message unless value
end
Doorkeeper::Application.transaction do
  app = Doorkeeper::Application.create!(name: 'MCP: Persistent test fixture', redirect_uri: 'https://example.test/callback',
                                      scopes: scopes.to_s, confidential: true)
  secret = app.plaintext_secret
  must(secret.present?, 'No plaintext test client secret')
  normal = Doorkeeper::Application.create!(name: 'MCP: Ordinary test fixture', redirect_uri: 'https://example.test/callback',
                                         scopes: scopes.to_s, confidential: true)
  normal_secret = normal.plaintext_secret
  make = ->(a) { Doorkeeper::AccessToken.create_for(application: a, resource_owner: owner.id, scopes: scopes, expires_in: 7200, use_refresh_token: true) }
  token = make.call(app)
  stock = make.call(normal)
  old_access = token.plaintext_token
  refresh = token.plaintext_refresh_token
  stock_refresh = stock.plaintext_refresh_token
  exchange = ->(a, key, raw) {
    credentials = Doorkeeper::OAuth::Client::Credentials.new(a.uid, key)
    row = Doorkeeper::AccessToken.by_refresh_token(raw)
    request = Doorkeeper::OAuth::RefreshTokenRequest.new(nil, row, credentials, {refresh_token: raw})
    request.authorize.body.stringify_keys.transform_values { |value| value.is_a?(Symbol) ? value.to_s : value }
  }
  wrong = exchange.call(app, 'wrong-secret', refresh)
  must(wrong['error'] == 'invalid_client', 'Wrong client secret accepted')
  must(exchange.call(normal, normal_secret, refresh)['error'] == 'invalid_grant', 'Cross-client refresh accepted')
  first = exchange.call(app, secret, refresh)
  must(first['refresh_token'] == refresh && first['access_token'] != old_access, 'Persistent refresh did not renew access')
  must(Doorkeeper::AccessToken.by_token(old_access).nil?, 'Prior access still resolves')
  second = exchange.call(app, secret, refresh)
  must(second['refresh_token'] == refresh && second['access_token'] != first['access_token'], 'Second persistent refresh failed')
  must(Doorkeeper::AccessToken.by_token(first['access_token']).nil?, 'Prior access still resolves after second renewal')
  ordinary = exchange.call(normal, normal_secret, stock_refresh)
  must(ordinary['refresh_token'].present? && ordinary['refresh_token'] != stock_refresh, 'Ordinary client rotation changed')
  Doorkeeper::AccessToken.by_refresh_token(refresh).revoke
  must(exchange.call(app, secret, refresh)['error'] == 'invalid_grant', 'Revocation did not stop persistent refresh')
  must(Doorkeeper::AccessToken.by_refresh_token(ordinary['refresh_token']).present?, 'Other client grant lost after revocation')
  admin_scopes = Doorkeeper::OAuth::Scopes.from_string((McpRedmine.scopes + ['admin']).join(' '))
  admin = Doorkeeper::Application.create!(name: 'MCP: Persistent Admin fixture', redirect_uri: 'https://example.test/admin',
                                          scopes: admin_scopes.to_s, confidential: true)
  admin_secret = admin.plaintext_secret
  admin_token = Doorkeeper::AccessToken.create_for(application: admin, resource_owner: owner.id, scopes: admin_scopes,
                                                   expires_in: 7200, use_refresh_token: true)
  admin_refresh = admin_token.plaintext_refresh_token
  result = exchange.call(admin, admin_secret, admin_refresh)
  must(result['refresh_token'] == admin_refresh && result['scope'].split.include?('admin'), 'Explicit admin refresh failed')
  owner.update_columns(admin: false)
  must(exchange.call(admin, admin_secret, admin_refresh)['error'] == 'invalid_grant', 'Demoted administrator renewed admin grant')
  owner.update_columns(admin: true)
  Doorkeeper::AccessToken.by_refresh_token(admin_refresh).revoke
  must(exchange.call(admin, admin_secret, admin_refresh)['error'] == 'invalid_grant', 'Revoked admin grant renewed')
  puts 'PASS: explicit administrator persistent refresh, demotion and revocation'
  puts 'PASS: confidential credentials, cross-client rejection, persistent renewal, ordinary rotation, independent revocation'
  raise ActiveRecord::Rollback
end
