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

  def self.run(flow, server, client_id, client_secret, test_renewal: false)
    operation = "#{flow} authorization"
    client = RingCentral.new(client_id, client_secret, server)
    yield client
    verify_access_token(client, operation)

    operation = 'Account lookup'
    status, account = lookup_account(client)
    puts "#{flow} authorization succeeded. Account lookup returned HTTP #{status} with an account ID."
    puts JSON.pretty_generate(account)

    if test_renewal
      operation = "#{flow} token renewal"
      previous_token = client.token
      if previous_token['grant_type'] == 'client_credentials'
        previous_token = previous_token.merge('expires_at' => Time.now.to_f - 1)
        client.token = previous_token
      else
        abort "#{operation} requires a refresh token from authorization." if previous_token['refresh_token'].to_s.empty?

        client.refresh
        verify_access_token(client, operation)
      end

      status, renewed_account = lookup_account(client)
      if client.token.equal?(previous_token) || renewed_account['id'] != account['id']
        abort "#{operation} did not renew the token and return the same account."
      end
      puts "#{operation} succeeded. Account lookup returned HTTP #{status} with the same account ID."
      puts JSON.pretty_generate(renewed_account)
    end
  rescue StandardError => error
    status = error.message[/\AHTTP status (\d{3}):/, 1]
    detail = status ? "HTTP #{status}" : error.class.name
    abort "#{operation} failed (#{detail})."
  end

  def self.verify_access_token(client, operation)
    access_token = client.token['access_token'] if client.token.is_a?(Hash)
    unless access_token.is_a?(String) && !access_token.empty?
      abort "#{operation} did not return an access token."
    end
  end

  def self.lookup_account(client)
    response = client.get('/restapi/v2/accounts/~')
    account = response.body
    unless (200..299).cover?(response.status) && account.is_a?(Hash) && !account['id'].to_s.strip.empty?
      abort "Account lookup returned HTTP #{response.status} without a successful account response."
    end
    [response.status, account]
  end
  private_class_method :verify_access_token, :lookup_account
end
