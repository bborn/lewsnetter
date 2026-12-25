# frozen_string_literal: true

module Oauth
  # RFC 7591 — OAuth Dynamic Client Registration.
  #
  # Lets MCP clients (Claude Desktop, Cursor, Codex) register themselves
  # without manual setup. They POST a JSON body with `redirect_uris` and
  # we return a `client_id` (+ `client_secret` if confidential).
  #
  # Mounted at POST /oauth/register, public, no CSRF (it's an API for
  # browser-less clients).
  class RegistrationsController < ActionController::Base
    include CloudflareClientIp

    # Registration is public, so cap what one caller can store. Real clients
    # (Claude Desktop, Cursor, Codex) send a short name and one to a few
    # loopback / custom-scheme redirect URIs.
    MAX_BODY_BYTES = 16.kilobytes
    MAX_CLIENT_NAME_LENGTH = 100
    MAX_REDIRECT_URIS = 10
    MAX_REDIRECT_URI_LENGTH = 2048

    # Each registration creates a database row, so throttle per client IP.
    # Counts every attempt, valid or not. The store is Rails.cache, which in
    # production is the on-disk file store shared by all Puma workers.
    RATE_LIMIT = 10
    RATE_LIMIT_WINDOW = 1.hour

    skip_before_action :verify_authenticity_token

    rate_limit to: RATE_LIMIT, within: RATE_LIMIT_WINDOW, by: -> { client_ip_bucket }, with: -> {
      response.set_header("Retry-After", RATE_LIMIT_WINDOW.to_i.to_s)
      render json: {error: "Too many registration requests, try again later"}, status: :too_many_requests
    }

    def create
      raw_body = request.body.read(MAX_BODY_BYTES + 1).to_s
      if raw_body.bytesize > MAX_BODY_BYTES
        render json: {error: "The request body is too large"}, status: :content_too_large
        return
      end

      params_hash = JSON.parse(raw_body)
      unless params_hash.is_a?(Hash)
        render json: {error: "The request body must be a JSON object"}, status: :bad_request
        return
      end

      uris = Array(params_hash["redirect_uris"])
      if uris.empty? || uris.join.blank?
        render json: {error: "redirect_uris is required"}, status: :bad_request
        return
      end
      unless uris.all?(String)
        render json: {error: "redirect_uris must be strings"}, status: :bad_request
        return
      end
      if uris.size > MAX_REDIRECT_URIS || uris.any? { |uri| uri.length > MAX_REDIRECT_URI_LENGTH }
        render json: {error: "redirect_uris is limited to #{MAX_REDIRECT_URIS} entries of #{MAX_REDIRECT_URI_LENGTH} characters"}, status: :bad_request
        return
      end
      redirect_uris = uris.join("\n")

      client_name = params_hash["client_name"].presence || "MCP client"
      unless client_name.is_a?(String) && client_name.length <= MAX_CLIENT_NAME_LENGTH
        render json: {error: "client_name must be a string of at most #{MAX_CLIENT_NAME_LENGTH} characters"}, status: :bad_request
        return
      end
      confidential = params_hash["token_endpoint_auth_method"] != "none"

      # Platform::Application is BulletTrain's Doorkeeper::Application class.
      # `team:` and `user:` are optional — for dynamic clients they're nil
      # until a user authorizes; the resulting access token's
      # resource_owner_id is what binds the token to a user.
      application = Platform::Application.create!(
        name: client_name,
        redirect_uri: redirect_uris,
        scopes: "mcp:read mcp:write",
        confidential: confidential
      )

      response_body = {
        client_id: application.uid,
        client_name: application.name,
        redirect_uris: application.redirect_uri.split("\n"),
        grant_types: ["authorization_code", "refresh_token"],
        response_types: ["code"],
        token_endpoint_auth_method: confidential ? "client_secret_post" : "none"
      }
      response_body[:client_secret] = application.secret if confidential

      render json: response_body, status: :created
    rescue JSON::ParserError
      render json: {error: "Invalid JSON body"}, status: :bad_request
    rescue ActiveRecord::RecordInvalid => e
      render json: {error: e.message}, status: :unprocessable_entity
    end
  end
end
