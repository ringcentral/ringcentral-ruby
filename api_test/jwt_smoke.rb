require_relative 'oauth_smoke'

server, client_id, client_secret, jwt = OAuthSmoke.load_config('RINGCENTRAL_JWT_TOKEN')

OAuthSmoke.run('JWT', server, client_id, client_secret, test_renewal: ARGV.include?('--test-renewal')) do |client|
  client.authorize(jwt: jwt)
end
