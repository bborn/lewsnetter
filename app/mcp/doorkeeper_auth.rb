# frozen_string_literal: true

module Mcp
  # Rack middleware that validates `Authorization: Bearer <token>` against
  # Doorkeeper::AccessToken (Lewsnetter's Platform::AccessToken). On success
  # it places the resolved user + their current team in the Rack env so the
  # MCP server can build an Mcp::Tool::Context. On failure it returns a
  # JSON-RPC 401 with code -32001 (server-defined "invalid token") plus a
  # WWW-Authenticate header per RFC 9728 pointing at the protected-resource
  # metadata document, so OAuth-aware MCP clients (Claude Desktop, etc.)
  # can discover the auth flow automatically.
  class DoorkeeperAuth
    JSONRPC_INVALID_TOKEN = -32001
    LAST_USED_INTERVAL = 1.hour

    def initialize(app)
      @app = app
    end

    def call(env)
      header = env["HTTP_AUTHORIZATION"]
      return error(env, 401, "Missing Bearer token") if header.blank?

      match = header.match(/\ABearer\s+(.+)\z/)
      return error(env, 401, "Invalid Authorization header") unless match

      token = Doorkeeper::AccessToken.by_token(match[1])
      return error(env, 401, "Invalid token") unless token&.acceptable?(nil)

      # First use of a renewed token retires the one before it. Doorkeeper does
      # this for its own controllers, which these requests don't go through.
      token.revoke_previous_refresh_token!

      user = User.find_by(id: token.resource_owner_id)
      return error(env, 401, "Token resource owner not found") if user.nil?

      # IMPORTANT: scope the request to the TOKEN's bound team, not
      # `user.current_team`. `users.current_team_id` is mutated any time the
      # user clicks around the web UI, so a sync token issued for Team A
      # would silently start acting on Team B once the same user viewed Team
      # B in the dashboard. The Platform::Application is the stable binding.
      # See docs/security/2026-05-19-data-isolation-audit.md (C2).
      application = token.application
      team = application&.team
      if team.nil?
        # Applications created via /oauth/register (RFC 7591 dynamic client
        # registration) have no team_id. Those tokens are unusable at the MCP
        # boundary until the application is bound to a team via the
        # Developers settings page. Reject explicitly so the client gets a
        # clear error rather than silently picking some team.
        return error(env, 401, "Token's application is not bound to a team. Provision a sync token at /account/teams/:id/developers.")
      end

      # The team comes from the application, so without this check a token
      # kept working after its user was removed from the team, and so did a
      # platform-agent token whose membership was gone. The /api/v1 side gets
      # the same guarantee from CanCan's membership-based abilities.
      unless team.memberships.where(user_id: user.id).exists?
        return error(env, 401, "Token's user is not a member of the application's team.")
      end

      record_last_use(token)

      env["mcp.user"] = user
      env["mcp.team"] = team
      env["mcp.scopes"] = token.scopes.to_a
      env["mcp.token_id"] = token.id
      @app.call(env)
    end

    private

    # Stamps last_used_at at most once per LAST_USED_INTERVAL, with a single
    # conditional UPDATE, so most requests do no write (SQLite has one
    # writer). A failed write is logged and ignored: it must never fail the
    # request.
    def record_last_use(token)
      now = Time.current
      # The token is already loaded, so a recent stamp costs no statement at
      # all. The WHERE below only guards two requests racing on a stale one.
      return if token.last_used_at && token.last_used_at >= now - LAST_USED_INTERVAL

      stale_use_scope(token, now).update_all(last_used_at: now)
    rescue => e
      Rails.logger.debug { "[mcp] could not record token last use: #{e.class}: #{e.message}" }
    end

    def stale_use_scope(token, now)
      Doorkeeper::AccessToken
        .where(id: token.id)
        .where("last_used_at IS NULL OR last_used_at < ?", now - LAST_USED_INTERVAL)
    end

    def error(env, status, message)
      body = {
        jsonrpc: "2.0",
        error: {code: JSONRPC_INVALID_TOKEN, message: message},
        id: nil
      }.to_json
      headers = {
        "content-type" => "application/json",
        "www-authenticate" => %(Bearer resource_metadata="#{resource_metadata_url(env)}")
      }
      [status, headers, [body]]
    end

    # Built the way WellKnownController builds the origin in the document
    # itself, so the two agree behind any chain of proxies.
    def resource_metadata_url(env)
      request = ActionDispatch::Request.new(env)
      origin = AllowedHosts.origin || "#{request.protocol}#{request.host_with_port}"
      "#{origin}/.well-known/oauth-protected-resource"
    end
  end
end
