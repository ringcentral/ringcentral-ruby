require 'digest'
require 'securerandom'
require 'uri'
require 'webrick'
require_relative 'oauth_smoke'

DEFAULT_REDIRECT_URI = 'http://localhost:5000/oauth2callback'

def loopback_callback(redirect_uri)
  callback = Addressable::URI.parse(redirect_uri)
  return callback if callback.scheme == 'http' && %w[localhost 127.0.0.1].include?(callback.host) &&
                     (1..65_535).cover?(callback.port) && !callback.userinfo && !callback.query && !callback.fragment
rescue Addressable::URI::InvalidURIError
  nil
end

def wait_for_authorization_code(client, callback, redirect_uri, verifier)
  state = SecureRandom.urlsafe_base64(32)
  challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
  login_url = client.authorize_uri(redirect_uri, state: state, code_challenge: challenge, code_challenge_method: 'S256')
  callback_path = callback.path.empty? ? '/' : callback.path
  results = Queue.new

  server = WEBrick::HTTPServer.new(
    BindAddress: callback.host, Port: callback.port, RequestTimeout: 5,
    AccessLog: [], Logger: WEBrick::Log.new(File::NULL),
    StartCallback: lambda do
      puts 'Open this URL in your browser and authorize the app.'
      puts login_url
      $stdout.flush
    end
  )
  server.mount_proc('/') do |request, response|
    response['Content-Type'] = 'text/plain; charset=utf-8'
    response['Cache-Control'] = 'no-store'
    unless request.request_method == 'GET' && request.request_uri.path == callback_path
      response.status = 404
      next
    end

    params = URI.decode_www_form(request.query_string.to_s).group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
    unless params['state'] == [state]
      response.status = 400
      response.body = 'OAuth state did not match. Use the URL printed in the terminal.'
      next
    end

    codes = params.fetch('code', [])
    code = codes.first if !params.key?('error') && codes.one? && !codes.first.empty?
    if code
      response.body = 'Authorization received. Return to the terminal for the smoke test result.'
    else
      response.status = 400
      response.body = 'Authorization failed. See the terminal for the smoke test result.'
    end
    results << code
    server.shutdown
  end

  timer = Thread.new { sleep 300; server.shutdown }
  server.start
  abort 'Timed out waiting for the authorization callback.' if results.empty?

  results.pop || abort('The authorization callback did not return a usable authorization code.')
rescue SystemCallError, SocketError
  abort "The authorization callback could not listen on #{callback.host}:#{callback.port}."
ensure
  timer&.kill
end

server, client_id, client_secret = OAuthSmoke.load_config
redirect_uri = ENV['RINGCENTRAL_REDIRECT_URI']
redirect_uri = DEFAULT_REDIRECT_URI if redirect_uri.to_s.empty?
callback = loopback_callback(redirect_uri)
abort "Set RINGCENTRAL_REDIRECT_URI to a registered HTTP loopback URL with a port, such as #{DEFAULT_REDIRECT_URI}." unless callback

OAuthSmoke.run('Authorization code', server, client_id, client_secret, test_renewal: ARGV.include?('--test-renewal')) do |client|
  verifier = SecureRandom.urlsafe_base64(32)
  code = wait_for_authorization_code(client, callback, redirect_uri, verifier)
  client.authorize(auth_code: code, redirect_uri: redirect_uri, verifier: verifier)
end
