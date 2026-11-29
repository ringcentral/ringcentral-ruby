require 'dotenv'
require 'json'
require_relative '../lib/ringcentral'

module OAuthSmoke
  def self.load_config(*extra_required)
    Dotenv.load(File.expand_path('../.env', __dir__), overwrite: true)

    required = %w[RINGCENTRAL_SERVER_URL RINGCENTRAL_CLIENT_ID RINGCENTRAL_CLIENT_SECRET] + extra_required
    missing = required.select { |name| ENV[name].to_s.strip.empty? }
    abort "Set #{missing.join(', ')} in .env or export them in your shell." unless missing.empty?

    ENV.values_at(*required)
  end

  def self.run(flow, server, client_id, client_secret)
    operation = "#{flow} authorization"
    client = RingCentral.new(client_id, client_secret, server)
    yield client
    access_token = client.token['access_token'] if client.token.is_a?(Hash)
    unless access_token.is_a?(String) && !access_token.empty?
      abort "#{operation} did not return an access token."
    end

    operation = 'Account lookup'
    response = client.get('/restapi/v2/accounts/~')
    account = response.body
    unless (200..299).cover?(response.status) && account.is_a?(Hash) && !account['id'].to_s.strip.empty?
      abort "Account lookup returned HTTP #{response.status} without a successful account response."
    end

    puts "#{flow} authorization succeeded. Account lookup returned HTTP #{response.status} with an account ID."
    puts JSON.pretty_generate(account)
  rescue StandardError => error
    status = error.message[/\AHTTP status (\d{3}):/, 1]
    detail = status ? "HTTP #{status}" : error.class.name
    abort "#{operation} failed (#{detail})."
  end
end
