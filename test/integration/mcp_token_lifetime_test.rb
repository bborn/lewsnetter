# frozen_string_literal: true

require "test_helper"

# How long an AI app's access token lasts, through the whole flow: register,
# approve, exchange the code, renew.
class McpTokenLifetimeTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  REDIRECT_URI = "https://client.example/callback"
  VERIFIER = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"

  setup do
    sign_in create(:onboarded_user)
  end

  test "tokens never expire unless a lifetime is set" do
    tokens = connect

    refute tokens.key?("expires_in")
    travel 1.year
    assert_equal 200, mcp_status(tokens["access_token"])
  end

  test "with a lifetime, tokens stop working when it ends and a renewal gets the same lifetime" do
    with_lifetime(1.hour.to_i) do
      tokens = connect
      assert_equal 3600, tokens["expires_in"]
      assert_equal 200, mcp_status(tokens["access_token"])

      travel 61.minutes
      assert_equal 401, mcp_status(tokens["access_token"])

      renewed = renew(tokens)
      assert_equal 3600, renewed["expires_in"]
      assert_equal 200, mcp_status(renewed["access_token"])
    end
  end

  test "changing the setting leaves connected apps with the lifetime they started with" do
    unlimited = connect
    with_lifetime(1.hour.to_i) do
      refute renew(unlimited).key?("expires_in")
    end

    hourly = with_lifetime(1.hour.to_i) { connect }
    with_lifetime(10.minutes.to_i) do
      assert_equal 3600, renew(hourly)["expires_in"]
      assert_equal 600, connect["expires_in"]
    end
  end

  test "approving a connected app again keeps its lifetime until its tokens are revoked" do
    unlimited = connect
    with_lifetime(1.hour.to_i) do
      again = approve(unlimited["client_id"])
      assert_equal unlimited["access_token"], again["access_token"]
      refute again.key?("expires_in")

      Platform::AccessToken.by_token(unlimited["access_token"]).revoke
      assert_equal 3600, approve(unlimited["client_id"])["expires_in"]
    end
  end

  private

  def with_lifetime(seconds)
    was = Rails.application.config.x.mcp_access_token_lifetime
    Rails.application.config.x.mcp_access_token_lifetime = seconds
    yield
  ensure
    Rails.application.config.x.mcp_access_token_lifetime = was
  end

  def connect
    post "/oauth/register",
      params: {redirect_uris: [REDIRECT_URI], client_name: "MCP client", token_endpoint_auth_method: "none"}.to_json,
      headers: {"Content-Type" => "application/json"}
    approve(JSON.parse(response.body).fetch("client_id"))
  end

  def approve(client_id)
    @client_id = client_id
    post "/oauth/authorize", params: {
      client_id: @client_id, redirect_uri: REDIRECT_URI, response_type: "code", scope: "mcp:read mcp:write",
      code_challenge: Base64.urlsafe_encode64(Digest::SHA256.digest(VERIFIER), padding: false),
      code_challenge_method: "S256"
    }
    code = Rack::Utils.parse_query(URI.parse(response.location).query).fetch("code")
    token_request(grant_type: "authorization_code", code: code, redirect_uri: REDIRECT_URI, code_verifier: VERIFIER)
      .merge("client_id" => @client_id)
  end

  def renew(tokens)
    @client_id = tokens["client_id"]
    token_request(grant_type: "refresh_token", refresh_token: tokens["refresh_token"])
  end

  def token_request(params)
    post "/oauth/token", params: params.merge(client_id: @client_id)
    assert_response :success
    JSON.parse(response.body)
  end

  def mcp_status(access_token)
    post "/mcp/messages",
      params: {jsonrpc: "2.0", id: 1, method: "tools/list"}.to_json,
      headers: {"Authorization" => "Bearer #{access_token}", "Content-Type" => "application/json"}
    response.status
  end
end
