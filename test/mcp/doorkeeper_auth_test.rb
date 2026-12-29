# frozen_string_literal: true

require "test_helper"

module Mcp
  class DoorkeeperAuthTest < ActiveSupport::TestCase
    setup do
      @user = create(:onboarded_user)
      @team = @user.current_team
      @app = create(:platform_application, team: @team)
      @token = Doorkeeper::AccessToken.create!(
        resource_owner_id: @user.id,
        application: @app,
        scopes: "read write delete",
        token: SecureRandom.hex
      )
      @inner = ->(env) { [200, {"content-type" => "application/json"}, [{ok: true, user_id: env["mcp.user"]&.id, team_id: env["mcp.team"]&.id}.to_json]] }
      @middleware = DoorkeeperAuth.new(@inner)
    end

    test "passes through with valid Bearer token" do
      env = Rack::MockRequest.env_for("/mcp", "HTTP_AUTHORIZATION" => "Bearer #{@token.token}", :method => "POST")
      status, _headers, body = @middleware.call(env)
      assert_equal 200, status
      payload = JSON.parse(body.first)
      assert_equal @user.id, payload["user_id"]
      assert_equal @team.id, payload["team_id"]
    end

    test "passes the token's scopes on to the MCP server" do
      seen = nil
      middleware = DoorkeeperAuth.new(->(env) {
        seen = env["mcp.scopes"]
        [200, {}, ["{}"]]
      })
      env = Rack::MockRequest.env_for("/mcp", "HTTP_AUTHORIZATION" => "Bearer #{@token.token}", :method => "POST")
      middleware.call(env)

      assert_equal %w[read write delete], seen
    end

    test "returns 401 JSON-RPC error when no Authorization header" do
      env = Rack::MockRequest.env_for("/mcp", method: "POST")
      status, headers, body = @middleware.call(env)
      assert_equal 401, status
      assert_equal "application/json", headers["content-type"]
      payload = JSON.parse(body.first)
      assert_equal(-32001, payload["error"]["code"])
      assert_match(/missing bearer token/i, payload["error"]["message"])
    end

    test "returns 401 when token is unknown" do
      env = Rack::MockRequest.env_for("/mcp", "HTTP_AUTHORIZATION" => "Bearer not-a-real-token", :method => "POST")
      status, _headers, body = @middleware.call(env)
      assert_equal 401, status
      payload = JSON.parse(body.first)
      assert_match(/invalid token/i, payload["error"]["message"])
    end

    test "returns 401 when token is revoked" do
      @token.revoke
      env = Rack::MockRequest.env_for("/mcp", "HTTP_AUTHORIZATION" => "Bearer #{@token.token}", :method => "POST")
      status, _headers, _body = @middleware.call(env)
      assert_equal 401, status
    end

    def call_with(token)
      env = Rack::MockRequest.env_for("/mcp", "HTTP_AUTHORIZATION" => "Bearer #{token.token}", :method => "POST")
      @middleware.call(env)
    end

    def count_updates
      count = 0
      sub = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        count += 1 if payload[:sql].match?(/\AUPDATE\b/i)
      end
      yield
      count
    ensure
      ActiveSupport::Notifications.unsubscribe(sub)
    end

    test "first use records last_used_at" do
      assert_nil @token.reload.last_used_at
      freeze_time do
        call_with(@token)
        assert_equal Time.current, @token.reload.last_used_at
      end
    end

    test "second use inside the hour does not write" do
      call_with(@token)
      stamped = @token.reload.last_used_at
      assert_not_nil stamped

      travel 30.minutes do
        writes = count_updates { call_with(@token) }
        assert_equal 0, writes
      end
      assert_equal stamped, @token.reload.last_used_at
    end

    test "use after an hour updates last_used_at" do
      call_with(@token)
      stamped = @token.reload.last_used_at

      travel 61.minutes do
        call_with(@token)
        assert_operator @token.reload.last_used_at, :>, stamped
      end
    end

    test "revoked token gets 401 and is not touched" do
      @token.revoke
      status, = call_with(@token)
      assert_equal 401, status
      assert_nil @token.reload.last_used_at
    end

    test "expired token gets 401 and is not touched" do
      @token.update_columns(expires_in: 60, created_at: 2.hours.ago)
      status, = call_with(@token)
      assert_equal 401, status
      assert_nil @token.reload.last_used_at
    end

    test "a failed last_used_at write does not fail the request" do
      failing = Object.new
      failing.define_singleton_method(:update_all) { |*| raise ActiveRecord::StatementInvalid, "database is locked" }
      @middleware.define_singleton_method(:stale_use_scope) { |*| failing }

      status, = call_with(@token)
      assert_equal 200, status
    end

    test "401 includes WWW-Authenticate header pointing at protected-resource metadata" do
      env = Rack::MockRequest.env_for("/mcp", method: "POST")
      _status, headers, _body = @middleware.call(env)
      assert headers["www-authenticate"].present?, "Expected www-authenticate header"
      assert_match(/Bearer/, headers["www-authenticate"])
      assert_match(%r{/.well-known/oauth-protected-resource}, headers["www-authenticate"])
    end

    test "the metadata URL is the one the metadata document is served from" do
      {
        {"HTTP_HOST" => "app.example.com"} => "http://app.example.com",
        {"HTTP_HOST" => "app.example.com:3000"} => "http://app.example.com:3000",
        {"HTTP_HOST" => "app.example.com", "HTTP_X_FORWARDED_PROTO" => "https"} => "https://app.example.com",
        # Each proxy in a chain appends its own value.
        {"HTTP_HOST" => "app.example.com", "HTTP_X_FORWARDED_PROTO" => "https, https"} => "https://app.example.com",
        # config.assume_ssl sets this in production.
        {"HTTP_HOST" => "app.example.com", "HTTP_X_FORWARDED_PROTO" => "https, http", "HTTPS" => "on"} => "https://app.example.com",
        {"HTTP_HOST" => "10.0.0.5:3000", "HTTP_X_FORWARDED_HOST" => "app.example.com", "HTTP_X_FORWARDED_PROTO" => "https"} => "https://app.example.com"
      }.each do |request_headers, origin|
        env = Rack::MockRequest.env_for("/mcp", request_headers.merge(method: "POST"))

        _status, headers, _body = @middleware.call(env)

        document = WellKnownController.action(:oauth_protected_resource)
          .call(Rack::MockRequest.env_for("/.well-known/oauth-protected-resource", request_headers)).last
        body = +""
        document.each { |part| body << part }
        assert_equal origin, JSON.parse(body)["resource"]
        assert_equal %(Bearer resource_metadata="#{origin}/.well-known/oauth-protected-resource"), headers["www-authenticate"]
      end
    end

    # ---- C2 regressions ---------------------------------------------------

    test "uses the token's application.team — NOT user.current_team — when user belongs to multiple teams" do
      # User is a member of both Team A and Team B. Token was minted for Team A.
      # User then "clicks around" Team B's web UI, which mutates
      # current_user.current_team_id to Team B. The MCP middleware must STILL
      # bind to Team A.
      other_team = create(:team)
      create(:membership, user: @user, team: other_team)
      @user.update!(current_team_id: other_team.id) # simulate UI flip

      env = Rack::MockRequest.env_for("/mcp", "HTTP_AUTHORIZATION" => "Bearer #{@token.token}", :method => "POST")
      status, _headers, body = @middleware.call(env)
      assert_equal 200, status
      payload = JSON.parse(body.first)
      assert_equal @team.id, payload["team_id"], "MCP must scope to the token's bound team, not user.current_team"
      refute_equal other_team.id, payload["team_id"]
    end

    test "rejects with 401 when the token's application has no team binding (RFC 7591 dynamic client)" do
      # Simulates a Platform::Application created via /oauth/register — those
      # have no team_id at all. Tokens minted against them must NOT be usable
      # at the MCP boundary.
      orphan_app = Platform::Application.create!(
        name: "Orphan MCP client",
        redirect_uri: "urn:ietf:wg:oauth:2.0:oob",
        scopes: "mcp:read mcp:write",
        confidential: true
      )
      orphan_token = Doorkeeper::AccessToken.create!(
        resource_owner_id: @user.id,
        application: orphan_app,
        scopes: "mcp:read mcp:write",
        token: SecureRandom.hex
      )

      env = Rack::MockRequest.env_for("/mcp", "HTTP_AUTHORIZATION" => "Bearer #{orphan_token.token}", :method => "POST")
      status, _headers, body = @middleware.call(env)
      assert_equal 401, status
      payload = JSON.parse(body.first)
      assert_match(/not bound to a team/i, payload["error"]["message"])
    end

    # ---- membership --------------------------------------------------------

    test "rejects a token whose user was removed from the application's team" do
      @team.memberships.where(user: @user).destroy_all

      env = Rack::MockRequest.env_for("/mcp", "HTTP_AUTHORIZATION" => "Bearer #{@token.token}", :method => "POST")
      status, _headers, body = @middleware.call(env)

      assert_equal 401, status, "a removed member must lose MCP access to the team"
      assert_match(/not a member/i, JSON.parse(body.first)["error"]["message"])
    end

    test "rejects a token whose user never belonged to the application's team" do
      outsider = create(:onboarded_user)
      token = Doorkeeper::AccessToken.create!(
        resource_owner_id: outsider.id,
        application: @app,
        scopes: "mcp:read mcp:write",
        token: SecureRandom.hex
      )

      env = Rack::MockRequest.env_for("/mcp", "HTTP_AUTHORIZATION" => "Bearer #{token.token}", :method => "POST")
      status, _headers, _body = @middleware.call(env)

      assert_equal 401, status
    end
  end
end
