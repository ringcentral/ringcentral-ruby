require_relative 'oauth_smoke'

OAuthSmoke.run('Client credentials', *OAuthSmoke.load_config, test_renewal: ARGV.include?('--test-renewal')) do |client|
  client.authorize
end
