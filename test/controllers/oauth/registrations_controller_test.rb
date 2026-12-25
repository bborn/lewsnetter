# frozen_string_literal: true

require "test_helper"

module Oauth
  class RegistrationsControllerTest < ActionDispatch::IntegrationTest
    test "POST /oauth/register creates a Platform::Application and returns client_id + secret" do
      assert_difference -> { Platform::Application.count }, 1 do
        post "/oauth/register",
          params: {redirect_uris: ["https://example.com/cb"], client_name: "Claude Desktop"}.to_json,
          headers: {"Content-Type" => "application/json"}
      end
      assert_response :created
      body = JSON.parse(response.body)
      assert body["client_id"].present?
      assert body["client_secret"].present?  # confidential by default
      assert_equal "Claude Desktop", body["client_name"]
      assert_includes body["redirect_uris"], "https://example.com/cb"
      assert_includes body["grant_types"], "authorization_code"
    end

    test "public client (token_endpoint_auth_method: none) returns no client_secret" do
      post "/oauth/register",
        params: {redirect_uris: ["http://localhost:8080/cb"], token_endpoint_auth_method: "none"}.to_json,
        headers: {"Content-Type" => "application/json"}
      assert_response :created
      body = JSON.parse(response.body)
      assert body["client_id"].present?
      refute body.key?("client_secret"), "public client should not get a secret"
      assert_equal "none", body["token_endpoint_auth_method"]
    end

    test "a JSON body that isn't an object is a 400" do
      ["null", "[]", "5", "true", %("redirect_uris")].each do |body|
        assert_no_difference -> { Platform::Application.count }, body do
          post "/oauth/register", params: body, headers: {"Content-Type" => "application/json"}
        end
        assert_response :bad_request, body
        assert_match(/JSON object/, response.parsed_body["error"], body)
      end
    end

    test "missing redirect_uris is a 400" do
      post "/oauth/register",
        params: {client_name: "x"}.to_json,
        headers: {"Content-Type" => "application/json"}
      assert_response :bad_request
      assert_match(/redirect_uris/, JSON.parse(response.body)["error"])
    end

    test "invalid JSON body is a 400" do
      post "/oauth/register",
        params: "not json",
        headers: {"Content-Type" => "application/json"}
      assert_response :bad_request
      assert_match(/Invalid JSON/i, JSON.parse(response.body)["error"])
    end

    def register(redirect_uri)
      post "/oauth/register",
        params: {redirect_uris: [redirect_uri], token_endpoint_auth_method: "none"}.to_json,
        headers: {"Content-Type" => "application/json"}
    end

    test "script redirect URIs are refused" do
      ["javascript://example.com/%0Aalert(1)", "data:text/html,hi", "vbscript://example.com/x"].each do |uri|
        assert_no_difference -> { Platform::Application.count }, uri do
          register(uri)
        end
        assert_response :unprocessable_entity, uri
      end
    end

    test "plain http redirect URIs are refused off loopback" do
      register("http://client.example/callback")
      assert_response :unprocessable_entity
    end

    test "native MCP client redirect URIs are accepted" do
      ["http://localhost:33418/callback", "http://127.0.0.1:6274/oauth/callback",
        "https://claude.ai/api/mcp/auth_callback", "cursor://anysphere.cursor-mcp/oauth/callback"].each do |uri|
        register(uri)
        assert_response :created, uri
      end
    end

    test "dynamic registration does not create a platform agent user or phantom access token" do
      assert_no_difference -> { User.count } do
        assert_no_difference -> { Doorkeeper::AccessToken.count } do
          post "/oauth/register",
            params: {redirect_uris: ["https://claude.ai/api/mcp/auth_callback"], client_name: "Claude Desktop"}.to_json,
            headers: {"Content-Type" => "application/json"}
        end
      end

      assert_response :created
      app = Platform::Application.find_by!(uid: response.parsed_body["client_id"])
      assert_nil app.user
      assert_nil app.membership
      assert_empty app.access_tokens
    end

    test "a dynamically registered application can be bound, renamed, and destroyed" do
      user = FactoryBot.create(:onboarded_user)
      team = user.current_team

      post "/oauth/register",
        params: {redirect_uris: ["https://claude.ai/api/mcp/auth_callback"], client_name: "Claude Desktop"}.to_json,
        headers: {"Content-Type" => "application/json"}
      assert_response :created

      app = Platform::Application.find_by!(uid: response.parsed_body["client_id"])
      Oauth::ApplicationTeamBinder.bind(application: app, resource_owner: user)
      app.reload.update!(name: "Claude Renamed")

      assert_difference -> { Platform::Application.count }, -1 do
        app.reload.destroy!
      end
      assert_equal team, Team.find(team.id)
    end

    test "a team with a bound dynamically registered application can be destroyed" do
      user = FactoryBot.create(:onboarded_user)
      team = user.current_team

      post "/oauth/register",
        params: {redirect_uris: ["https://claude.ai/api/mcp/auth_callback"], client_name: "Claude Desktop"}.to_json,
        headers: {"Content-Type" => "application/json"}
      assert_response :created

      app = Platform::Application.find_by!(uid: response.parsed_body["client_id"])
      Oauth::ApplicationTeamBinder.bind(application: app, resource_owner: user)

      assert_difference -> { Team.count }, -1 do
        team.reload.destroy!
      end
      assert_nil Platform::Application.find_by(id: app.id)
    end

    test "destroying a legacy dynamic application with an orphan agent user and no membership cleans up cleanly" do
      user = FactoryBot.create(:onboarded_user)
      team = user.current_team

      post "/oauth/register",
        params: {redirect_uris: ["https://claude.ai/api/mcp/auth_callback"], client_name: "Legacy MCP"}.to_json,
        headers: {"Content-Type" => "application/json"}
      assert_response :created

      app = Platform::Application.find_by!(uid: response.parsed_body["client_id"])
      Oauth::ApplicationTeamBinder.bind(application: app, resource_owner: user)

      # What registration left behind before this fix: an agent user with no
      # membership.
      password = "Legacy-#{SecureRandom.hex(12)}!9Z"
      orphan_user = app.reload.user || User.create!(
        email: "noreply+#{SecureRandom.hex}@bullettrain.co",
        password: password,
        password_confirmation: password,
        first_name: app.name,
        platform_agent_of_id: app.id
      )

      assert_nil app.reload.membership
      assert_equal orphan_user, app.user

      assert_difference -> { Team.count }, -1 do
        team.reload.destroy!
      end
      assert_nil Platform::Application.find_by(id: app.id)
      assert_nil User.find_by(id: orphan_user.id)
    end

    test "team-scoped Platform::Application still provisions and cleans up its platform agent" do
      user = FactoryBot.create(:onboarded_user)
      team = user.current_team

      app = Platform::Application.create!(
        team: team,
        name: "Team Sync App",
        redirect_uri: "urn:ietf:wg:oauth:2.0:oob",
        scopes: "read write delete"
      )

      assert_predicate app.user, :present?
      assert_predicate app.membership, :persisted?
      assert_equal 1, app.access_tokens.where(provisioned: true).count

      agent_user_id = app.user.id
      app.reload.destroy!

      assert_nil User.find_by(id: agent_user_id)
    end
  end
end
