RSpec.describe RingCentral, 'authorization' do
  let(:client) { described_class.new('app-id', 'app-secret') }
  let(:stubs) { Faraday::Adapter::Test::Stubs.new }
  let(:token_path) { '/restapi/oauth/token' }
  let(:json_headers) { { 'Content-Type' => 'application/json' } }

  before do
    client.instance_variable_get(:@faraday).adapter :test, stubs
  end

  after { stubs.verify_stubbed_calls }

  def stub_token_exchange(parameters, token)
    stubs.post(token_path) do |request|
      expect(request.request_headers['Authorization']).to eq('Basic YXBwLWlkOmFwcC1zZWNyZXQ=')
      expect(request.request_headers['Content-Type']).to eq('application/x-www-form-urlencoded')
      expect(URI.decode_www_form(request.body).to_h).to eq(parameters)
      [200, json_headers, JSON.generate(token)]
    end
  end

  it 'authorizes an app with no keywords and no password deprecation warning' do
    stub_token_exchange({ 'grant_type' => 'client_credentials' }, { 'access_token' => 'app-token' })

    expect { client.authorize }.not_to output.to_stderr
    expect(client.token).to eq('access_token' => 'app-token', 'grant_type' => 'client_credentials')
  end

  it 'renews an app token through the same exchange and retains the grant marker' do
    client.token = { 'access_token' => 'old-app-token', 'grant_type' => 'client_credentials' }
    stub_token_exchange({ 'grant_type' => 'client_credentials' }, { 'access_token' => 'new-app-token' })

    expect(client.refresh).to eq('access_token' => 'new-app-token', 'grant_type' => 'client_credentials')
    expect(client.token).to eq('access_token' => 'new-app-token', 'grant_type' => 'client_credentials')
  end

  it 'keeps an explicit nil JWT on the legacy authorization path' do
    stub_token_exchange(
      { 'grant_type' => 'password', 'username' => '', 'extension' => '', 'password' => '' },
      { 'access_token' => 'legacy-token' }
    )

    expect { client.authorize(jwt: nil) }.to output(/Password auth is deprecated/).to_stderr
    expect(client.token).to eq('access_token' => 'legacy-token')
  end

  it 'renews a JWT-authorized token without a grant marker through the legacy exchange' do
    stub_token_exchange(
      { 'grant_type' => 'urn:ietf:params:oauth:grant-type:jwt-bearer', 'assertion' => 'jwt' },
      { 'access_token' => 'user-token', 'refresh_token' => 'old-refresh' }
    )
    stub_token_exchange(
      { 'grant_type' => 'refresh_token', 'refresh_token' => 'old-refresh' },
      { 'access_token' => 'new-user-token', 'refresh_token' => 'new-refresh' }
    )

    client.authorize(jwt: 'jwt')
    client.refresh

    expect(client.token).to eq('access_token' => 'new-user-token', 'refresh_token' => 'new-refresh')
  end

  it 'keeps tokens with a different grant marker on the legacy refresh path' do
    client.token = { 'access_token' => 'user-token', 'refresh_token' => 'old-refresh', 'grant_type' => 'authorization_code' }
    stub_token_exchange(
      { 'grant_type' => 'refresh_token', 'refresh_token' => 'old-refresh' },
      { 'access_token' => 'new-user-token' }
    )

    client.refresh

    expect(client.token).to eq('access_token' => 'new-user-token')
  end

  it 'uses the existing timer to renew an app token when enabled before authorization' do
    client.auto_refresh = true
    timer = instance_double(Concurrent::TimerTask, execute: nil, shutdown: nil)
    refresh_task = nil
    allow(Concurrent::TimerTask).to receive(:new).with(execution_interval: 3480, timeout_interval: 60) do |**_options, &task|
      refresh_task = task
      timer
    end

    stub_token_exchange(
      { 'grant_type' => 'client_credentials' },
      { 'access_token' => 'old-app-token', 'expires_in' => 3600 }
    )
    stub_token_exchange(
      { 'grant_type' => 'client_credentials' },
      { 'access_token' => 'new-app-token', 'expires_in' => 3600 }
    )

    client.authorize
    expect(timer).to have_received(:execute).once
    refresh_task.call

    expect(client.token).to include('access_token' => 'new-app-token', 'grant_type' => 'client_credentials')
    expect(timer).to have_received(:shutdown).once
    expect(timer).to have_received(:execute).twice
  end

  it 'returns a 401 for an expired app token without renewing or replaying the request' do
    client.token = { 'access_token' => 'expired-app-token', 'grant_type' => 'client_credentials', 'expires_at' => 0 }
    allow(stubs).to receive(:match).and_call_original
    stubs.get('/restapi/v2/accounts/~', { 'Authorization' => 'Bearer expired-app-token' }) do
      [401, json_headers, '{"error":"Token expired"}']
    end

    expect { client.get('/restapi/v2/accounts/~') }.to raise_error(RuntimeError, /HTTP status 401/)
    expect(stubs).to have_received(:match).once
  end
end
