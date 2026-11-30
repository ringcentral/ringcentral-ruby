require 'base64'
require 'addressable/uri'
require 'json'
require 'monitor'
require 'concurrent'
require 'faraday'
require 'faraday/multipart'

class RingCentral
  TOKEN_ENDPOINT = '/restapi/oauth/token'
  CLIENT_CREDENTIALS_GRANT = 'client_credentials'
  private_constant :TOKEN_ENDPOINT, :CLIENT_CREDENTIALS_GRANT

  def self.PRODUCTION_SERVER
    'https://platform.ringcentral.com'
  end

  attr_reader :client_id, :client_secret, :server, :token
  attr_accessor :auto_refresh, :debug_mode

  def initialize(client_id, client_secret, server = RingCentral.PRODUCTION_SERVER, debug_mode = false)
    @client_id = client_id
    @client_secret = client_secret
    @server = server
    @auto_refresh = false
    @debug_mode = debug_mode
    @token = nil
    @timer = nil
    @authorization_lock = Monitor.new
    @faraday = Faraday.new(url: server, request: { params_encoder: Faraday::FlatParamsEncoder }) do |faraday|
      faraday.request :multipart
      faraday.request :url_encoded
      faraday.response :json, content_type: /\bjson$/
      faraday.adapter Faraday.default_adapter
    end
  end

  def token=(value)
    @authorization_lock.synchronize do
      @timer&.shutdown
      @timer = nil
      @token = value
      @rejected_app_token = nil
      interval = refresh_interval(value) if @auto_refresh && value
      return unless interval

      @timer = Concurrent::TimerTask.new(execution_interval: interval, timeout_interval: 60) do
        @authorization_lock.synchronize { refresh if @token.equal?(value) }
      end
      @timer.execute
    end
  end

  # Call without arguments to authorize using the client credentials grant.
  # User authorization accepts jwt, auth_code with redirect_uri and optional
  # verifier, or the deprecated username, password and optional extension.
  def authorize(**options)
    @authorization_lock.synchronize do
      if options.empty?
        validate_client_credentials
        self.token = nil
        return exchange_client_credentials
      end

      payload = user_authorization_payload(**options)
      self.token = nil
      self.token = post(TOKEN_ENDPOINT, payload: payload).body
    end
  end

  def refresh
    @authorization_lock.synchronize do
      if client_credentials_token?(@token)
        validate_client_credentials
        return exchange_client_credentials
      end

      refresh_token = @token['refresh_token'] if @token
      return if refresh_token.to_s.empty?

      self.token = nil
      self.token = post(TOKEN_ENDPOINT, payload: { grant_type: 'refresh_token', refresh_token: refresh_token }).body
    end
  end

  def revoke
    @authorization_lock.synchronize do
      return if @token == nil

      payload = { token: @token['access_token'] }
      self.token = nil
      post('/restapi/oauth/revoke', payload: payload)
    end
  end

  def authorize_uri(redirect_uri, hash = {})
    hash[:response_type] = 'code'
    hash[:redirect_uri] = redirect_uri
    hash[:client_id] = @client_id
    uri = Addressable::URI.parse(@server) + '/restapi/oauth/authorize'
    uri.query_values = hash
    uri.to_s
  end

  def get(endpoint, params = {})
    request(endpoint) do |token|
      @faraday.get do |req|
        req.url endpoint
        req.params = params
        req.headers = headers(token)
      end
    end
  end

  def post(endpoint, payload: nil, params: {}, files: nil)
    multipart = files && files.size > 0
    request(endpoint, retry_unauthorized: !multipart) do |token|
      @faraday.post do |req|
        req.url endpoint
        req.params = params
        req.headers = headers(token)
        if multipart # send fax or MMS
          io = StringIO.new(payload.to_json)
          req.body = {
            json: Faraday::UploadIO.new(io, 'application/json'),
            attachment: files.map { |file| Faraday::UploadIO.new(file[0], file[1]) },
          }
        elsif payload != nil && token != nil
          req.headers['Content-Type'] = 'application/json'
          req.body = payload.to_json
        else
          req.body = payload
        end
      end
    end
  end

  def put(endpoint, payload: nil, params: {}, files: nil)
    request(endpoint) do |token|
      @faraday.put do |req|
        req.url endpoint
        req.params = params
        req.headers = headers(token).merge({ 'Content-Type': 'application/json' })
        req.body = payload.to_json
      end
    end
  end

  def patch(endpoint, payload: nil, params: {}, files: nil)
    request(endpoint) do |token|
      @faraday.patch do |req|
        req.url endpoint
        req.params = params
        req.headers = headers(token).merge({ 'Content-Type': 'application/json' })
        req.body = payload.to_json
      end
    end
  end

  def delete(endpoint, params = {})
    request(endpoint) do |token|
      @faraday.delete do |req|
        req.url endpoint
        req.params = params
        req.headers = headers(token)
      end
    end
  end

  private

    def validate_client_credentials
      if @client_id.to_s.empty? || @client_secret.to_s.empty?
        raise ArgumentError, 'Client credentials authorization requires a client ID and client secret'
      end
    end

    def client_credentials_token?(token)
      token.is_a?(Hash) && token['grant_type'] == CLIENT_CREDENTIALS_GRANT
    end

    def exchange_client_credentials
      token = post(TOKEN_ENDPOINT, payload: { grant_type: CLIENT_CREDENTIALS_GRANT }).body
      access_token = token['access_token'] if token.is_a?(Hash)
      unless access_token.is_a?(String) && !access_token.empty?
        raise 'Malformed OAuth response: missing access token'
      end

      expires_in = Float(token['expires_in'], exception: false)
      token = token.merge('grant_type' => CLIENT_CREDENTIALS_GRANT)
      token['expires_at'] = Time.now.to_f + expires_in if expires_in&.finite?
      self.token = token
    end

    def refresh_interval(token)
      if client_credentials_token?(token)
        expires_at = Float(token['expires_at'], exception: false)
        if expires_at&.finite?
          remaining = expires_at - Time.now.to_f
          return [remaining - [remaining / 2, 120].min, 1].max
        end
      elsif !token['refresh_token'].to_s.empty?
        return token['expires_in'] - 120
      end
    end

    def current_app_token
      expires_at = Float(@token['expires_at'], exception: false)
      expires_in = Float(@token['expires_in'], exception: false)
      lead_time = expires_in&.positive? ? [expires_in / 2, 60].min : 0
      if @rejected_app_token.equal?(@token) || @token['access_token'].to_s.empty? ||
         (expires_at && expires_at <= Time.now.to_f + lead_time)
        refresh
      end
      @token
    end

    def request(endpoint, retry_unauthorized: true)
      token, renew_app_token = @authorization_lock.synchronize do
        token = endpoint == TOKEN_ENDPOINT ? nil : @token
        renew = client_credentials_token?(token) && same_origin?(endpoint)
        [renew ? current_app_token : token, renew]
      end
      response = yield token

      if renew_app_token && response.status == 401
        retry_token = @authorization_lock.synchronize do
          if client_credentials_token?(@token)
            @rejected_app_token = token if @token.equal?(token)
            current_app_token if retry_unauthorized
          end
        end
        response = yield retry_token if retry_token
      end

      puts response.status, response.body if @debug_mode
      if response.status >= 400
        raise "HTTP status #{response.status}: \n\nheaders: #{response.headers}\n\nbody: #{response.body}"
      end
      response
    end

    def same_origin?(endpoint)
      url = @faraday.build_url(endpoint)
      origin = @faraday.url_prefix
      url.scheme == origin.scheme && url.host&.casecmp?(origin.host) && url.port == origin.port
    end

    def user_authorization_payload(username: nil, extension: nil, password: nil, auth_code: nil, redirect_uri: nil, jwt: nil, verifier: nil)
      if auth_code != nil
        payload = {
          grant_type: 'authorization_code',
          code: auth_code,
          redirect_uri: redirect_uri,
        }
        payload['code_verifier'] = verifier if verifier != nil
        payload
      elsif jwt != nil
        {
          grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
          assertion: jwt
        }
      else
        warn('Password auth is deprecated. Use JWT auth or OAuth instead.')
        {
          grant_type: 'password',
          username: username,
          extension: extension,
          password: password,
        }
      end
    end

    def basic_key
      Base64.encode64("#{@client_id}:#{@client_secret}").gsub(/\s/, '')
    end

    def headers(token)
      user_agent_header = "ringcentral/ringcentral-ruby Ruby #{RUBY_VERSION} #{RUBY_PLATFORM}"
      {
        'Authorization': token ? "Bearer #{token['access_token']}" : "Basic #{basic_key}",
        'X-User-Agent': user_agent_header,
      }
    end
end
