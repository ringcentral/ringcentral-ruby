RSpec.describe RingCentral, 'OAuth authorization' do
  let(:client) { RingCentral.new('client-id', 'client-secret') }
  let(:stubs) { Faraday::Adapter::Test::Stubs.new }
  let(:token_path) { '/restapi/oauth/token' }
  let(:json_headers) { { 'Content-Type' => 'application/json' } }

  before do
    client.instance_variable_get(:@faraday).adapter :test, stubs
  end

  after { stubs.verify_stubbed_calls }

  it 'exchanges the app credentials and uses the new bearer token for account lookup' do
    client.token = { 'access_token' => 'user-token', 'refresh_token' => 'user-refresh-token' }
    stubs.post(token_path) do |request|
      expect(request.request_headers['Authorization']).to eq("Basic #{Base64.strict_encode64('client-id:client-secret')}")
      expect(request.request_headers['Content-Type']).to eq('application/x-www-form-urlencoded')
      expect(request.body).to eq('grant_type=client_credentials')
      [200, json_headers, '{"access_token":"app-token","expires_in":3600}']
    end
    stubs.get('/restapi/v2/accounts/~', { 'Authorization' => 'Bearer app-token' }) do
      [200, json_headers, '{"id":"account-id"}']
    end

    expect(client.authorize).to eq('access_token' => 'app-token', 'expires_in' => 3600)
    expect(client.token).to eq('access_token' => 'app-token', 'expires_in' => 3600)
    expect(client.get('/restapi/v2/accounts/~').body).to eq('id' => 'account-id')
  end

  it 'keeps a token without a refresh token and allows authorization again' do
    client.auto_refresh = true
    expect(Concurrent::TimerTask).not_to receive(:new)
    stubs.post(token_path, 'grant_type=client_credentials') do
      [200, json_headers, '{"access_token":"first-token","expires_in":3600}']
    end

    client.authorize
    expect(client.refresh).to be_nil
    expect(client.token['access_token']).to eq('first-token')

    stubs.post(token_path, 'grant_type=client_credentials') do
      [200, json_headers, '{"access_token":"second-token","expires_in":3600}']
    end
    expect(client.authorize['access_token']).to eq('second-token')
  end

  it 'requires both application credentials before making a request' do
    [RingCentral.new('', 'client-secret'), RingCentral.new('client-id', nil)].each do |unconfigured_client|
      expect(unconfigured_client).not_to receive(:post)
      expect { unconfigured_client.authorize }.to raise_error(ArgumentError, /requires a client ID and client secret/)
    end
  end

  it 'rejects a token response without an access token' do
    stubs.post(token_path) { [200, json_headers, '{"expires_in":3600}'] }

    expect { client.authorize }.to raise_error('Malformed OAuth response: missing access token')
    expect(client.token).to be_nil
  end

  it 'keeps a supplied nil JWT on the legacy authorization path' do
    stubs.post(token_path) do |request|
      expect(request.body).to include('grant_type=password')
      [400, json_headers, '{}']
    end

    expect do
      expect { client.authorize(jwt: nil) }.to raise_error(/HTTP status 400/)
    end.to output(/Password auth is deprecated/).to_stderr
  end

  it 'continues to prefer an authorization code and send its PKCE verifier' do
    stubs.post(token_path) do |request|
      expect(URI.decode_www_form(request.body).to_h).to eq(
        'grant_type' => 'authorization_code', 'code' => 'auth-code',
        'redirect_uri' => 'https://example.com', 'code_verifier' => 'verifier'
      )
      [200, json_headers, '{"access_token":"user-token","refresh_token":"user-refresh-token"}']
    end

    client.authorize(auth_code: 'auth-code', redirect_uri: 'https://example.com', verifier: 'verifier', jwt: 'unused-jwt')
    expect(client.token['refresh_token']).to eq('user-refresh-token')
  end

  it 'keeps explicit password authorization and its deprecation warning' do
    stubs.post(token_path) do |request|
      expect(URI.decode_www_form(request.body).to_h).to eq(
        'grant_type' => 'password', 'username' => 'test-user', 'extension' => '101', 'password' => 'test-password'
      )
      [200, json_headers, '{"access_token":"user-token"}']
    end

    expect do
      client.authorize(username: 'test-user', extension: '101', password: 'test-password')
    end.to output(/Password auth is deprecated/).to_stderr
    expect(client.token['access_token']).to eq('user-token')
  end

  it 'refreshes and revokes a JWT token while managing its automatic refresh timer' do
    client.auto_refresh = true
    login_timer = instance_double(Concurrent::TimerTask)
    refresh_timer = instance_double(Concurrent::TimerTask)
    expect(Concurrent::TimerTask).to receive(:new).with(execution_interval: 3480, timeout_interval: 60)
      .ordered.and_return(login_timer)
    expect(login_timer).to receive(:execute).ordered
    expect(login_timer).to receive(:shutdown).ordered
    expect(Concurrent::TimerTask).to receive(:new).with(execution_interval: 1680, timeout_interval: 60)
      .ordered.and_return(refresh_timer)
    expect(refresh_timer).to receive(:execute).ordered
    expect(refresh_timer).to receive(:shutdown).ordered

    basic_headers = { 'Authorization' => "Basic #{Base64.strict_encode64('client-id:client-secret')}" }
    stubs.post(token_path, nil, basic_headers) do |request|
      expect(URI.decode_www_form(request.body).to_h).to eq(
        'grant_type' => 'urn:ietf:params:oauth:grant-type:jwt-bearer', 'assertion' => 'test-jwt'
      )
      [200, json_headers, '{"access_token":"initial-token","refresh_token":"initial-refresh-token","expires_in":3600}']
    end
    stubs.post(token_path, 'grant_type=refresh_token&refresh_token=initial-refresh-token', basic_headers) do
      [200, json_headers, '{"access_token":"refreshed-token","refresh_token":"new-refresh-token","expires_in":1800}']
    end
    stubs.post('/restapi/oauth/revoke', 'token=refreshed-token', basic_headers) { [200, json_headers, '{}'] }

    expect(client.authorize(jwt: 'test-jwt')['access_token']).to eq('initial-token')
    expect(client.refresh['access_token']).to eq('refreshed-token')
    client.revoke
    expect(client.token).to be_nil
  end
end
