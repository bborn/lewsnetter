# frozen_string_literal: true

require "test_helper"

# A refresh token is good for one renewal. The old one stays valid until the
# new access token is first used, so a client that lost the reply can ask
# again. After that, seeing the old one again means two parties hold it, and
# the whole connection ends.
class OauthRefreshReuseTest < ActionDispatch::IntegrationTest
  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    @client = Platform::Application.create!(
      name: "MCP client", redirect_uri: "https://client.example/callback",
      scopes: "mcp:read mcp:write", confidential: false, team: @team
    )
    @first = connect
  end

  test "the old refresh token can be retried until the new access token is used" do
    renew(@first.refresh_token)
    retried = renew(@first.refresh_token)

    assert_equal 200, mcp_status(retried["access_token"])
  end

  test "using the new access token over MCP retires the old tokens" do
    second = renew(@first.refresh_token)
    assert_equal 200, mcp_status(@first.token), "the old access token works until the new one is used"

    assert_equal 200, mcp_status(second["access_token"])

    assert_equal 401, mcp_status(@first.token)
    assert_equal 200, mcp_status(second["access_token"])
  end

  test "reusing a retired refresh token ends the whole connection" do
    second = renew(@first.refresh_token)
    mcp_status(second["access_token"])
    third = renew(second["refresh_token"])
    mcp_status(third["access_token"])

    assert_refused @first.refresh_token

    assert_equal 401, mcp_status(third["access_token"])
    assert_refused third["refresh_token"]
  end

  test "ending a connection is logged once, without any token" do
    second = renew(@first.refresh_token)
    mcp_status(second["access_token"])

    log = capture_log { 2.times { assert_refused @first.refresh_token } }

    lines = log.lines.grep(/connection ended/)
    connection = @first.reload.connection_id
    assert_equal 1, lines.size
    assert_includes lines.first, "application=#{@client.id} connection=#{connection} revoked=1"
    [@first.token, @first.refresh_token, second["access_token"], second["refresh_token"]].each do |secret|
      refute_includes lines.first, secret
    end
  end

  test "reuse also ends a renewal nobody has used yet" do
    second = renew(@first.refresh_token)
    unused = renew(@first.refresh_token)
    mcp_status(second["access_token"])

    assert_refused @first.refresh_token

    assert_equal 401, mcp_status(unused["access_token"])
    assert_refused unused["refresh_token"]
  end

  test "reuse leaves the user's other connections alone" do
    same_app = connect
    other_app = create(:platform_application, team: @team)
    other = connect(other_app)
    second = renew(@first.refresh_token)
    mcp_status(second["access_token"])

    assert_refused @first.refresh_token
    assert_equal 401, mcp_status(second["access_token"])

    assert_equal 200, mcp_status(same_app.token)
    assert_equal 200, mcp_status(other.token)
    assert_equal 200, mcp_status(renew(same_app.refresh_token)["access_token"])
  end

  test "reusing a token retired before connections were recorded touches nothing else" do
    old = connect
    current = connect
    [old, current].each { |token| token.update_columns(connection_id: nil) }
    old.revoke

    assert_refused old.refresh_token

    assert_equal 200, mcp_status(current.token)
  end

  test "a token issued before connections were recorded is protected from its next renewal" do
    @first.update_columns(connection_id: nil)
    second = renew(@first.refresh_token)
    mcp_status(second["access_token"])

    assert_refused @first.refresh_token

    assert_equal 401, mcp_status(second["access_token"])
  end

  private

  def capture_log
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    Rails.logger.broadcast_to(logger)
    yield
    io.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  def connect(application = @client)
    Platform::AccessToken.create!(
      resource_owner_id: @user.id, application: application,
      scopes: "mcp:read mcp:write", use_refresh_token: true
    )
  end

  def request_renewal(refresh_token)
    post "/oauth/token", params: {
      grant_type: "refresh_token", refresh_token: refresh_token, client_id: @client.uid
    }
    JSON.parse(response.body)
  end

  def renew(refresh_token)
    request_renewal(refresh_token).tap { assert_response :success }
  end

  def assert_refused(refresh_token)
    body = request_renewal(refresh_token)
    assert_response :bad_request
    assert_equal "invalid_grant", body["error"]
  end

  def mcp_status(access_token)
    post "/mcp/messages",
      params: {jsonrpc: "2.0", id: 1, method: "tools/list"}.to_json,
      headers: {"Authorization" => "Bearer #{access_token}", "Content-Type" => "application/json"}
    response.status
  end
end
