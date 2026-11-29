require_relative 'oauth_smoke'

OAuthSmoke.run('Client credentials', *OAuthSmoke.load_config) do |client|
  client.authorize
end
