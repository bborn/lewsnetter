# frozen_string_literal: true

# Centralizes LLM config. Read order:
#   1. ENV (ANTHROPIC_API_KEY, LLM_BASE_URL, LLM_DEFAULT_MODEL, LLM_PROVIDER)
#   2. credentials.llm namespace (provider, api_key, base_url, default_model)
#   3. credentials.anthropic.api_key (backwards compat with the old setup)
#
# `usable?` is the boolean predicate every degradation check uses. When false,
# AI::* services run in stub mode and the MCP llm_* tools return a structured
# "not configured" error instead of attempting a real call.
module Llm
  class Configuration
    DEFAULT_MODEL = "claude-sonnet-4-6"
    DEFAULT_PROVIDER = :anthropic
    DEFAULT_MAX_STEPS = 40

    def self.current
      new(
        credentials: begin
          Rails.application.credentials.config
        rescue
          {}
        end,
        env: ENV.to_h
      )
    end

    def initialize(credentials:, env:)
      @credentials = credentials || {}
      @env = env || {}
    end

    def usable?
      api_key.present? || gateway_holds_key?
    end

    # With Cloudflare's Stored Keys the provider key lives in the gateway, so
    # its URL and token are enough (see cloudflare_ai_gateway.rb).
    def gateway_holds_key?
      cf_aig_token.present? && base_url.present? && provider.in?([:anthropic, :cloudflare])
    end

    # Whether the model being called is Anthropic's. The legal pages name the
    # provider from this.
    def anthropic?
      usable? && anthropic_model?
    end

    # Whether default_model is one of Anthropic's, with or without a key here.
    def anthropic_model? = provider.in?([:anthropic, :cloudflare])

    # Whether requests pass through Cloudflare AI Gateway.
    def cloudflare_gateway?
      return false if base_url.blank?

      cf_aig_token.present? || base_url.include?("//gateway.ai.cloudflare.com/")
    end

    def api_key
      @env["ANTHROPIC_API_KEY"].presence ||
        llm_namespace[:api_key].presence ||
        anthropic_namespace[:api_key].presence
    end

    def provider
      raw = @env["LLM_PROVIDER"].presence || llm_namespace[:provider]
      raw ? raw.to_sym : DEFAULT_PROVIDER
    end

    def base_url
      @env["LLM_BASE_URL"].presence || llm_namespace[:base_url].presence
    end

    # Cloudflare AI Gateway "Authenticated Gateway" token. When present we
    # send `cf-aig-authorization: Bearer <token>` instead of the upstream
    # provider key. Pairs with Cloudflare's BYOK / Stored Keys feature where
    # CF holds the Anthropic key and attaches it on the way out.
    def cf_aig_token
      @env["CF_AIG_TOKEN"].presence || llm_namespace[:cf_aig_token].presence
    end

    def default_model
      @env["LLM_DEFAULT_MODEL"].presence || llm_namespace[:default_model].presence || DEFAULT_MODEL
    end

    # Tool calls the agent may make for one message, so that a loop ends. A
    # person can always tell it to carry on.
    def agent_max_steps
      raw = @env["AI_MAX_STEPS"].presence || llm_namespace[:max_steps].to_s.presence || DEFAULT_MAX_STEPS.to_s
      raise ArgumentError, "AI_MAX_STEPS must be a number from 1, like 40" unless raw.match?(/\A[1-9]\d*\z/)

      raw.to_i
    end

    # Limits on what teams may use, in dollars a month (AI::Allowance). Nil, the
    # default, is no limit. A value that isn't an amount stops the app from
    # starting (config/initializers/ruby_llm.rb), so a typo isn't "no limit".
    def ai_monthly_limit_per_team = dollars("AI_MONTHLY_LIMIT_PER_TEAM", :monthly_limit_per_team)

    def ai_monthly_limit_all_teams = dollars("AI_MONTHLY_LIMIT_ALL_TEAMS", :monthly_limit_all_teams)

    def ai_limited? = !(ai_monthly_limit_per_team || ai_monthly_limit_all_teams).nil?

    # Who hears that a team, or all of them, used 80% and 100%.
    def ai_limit_notes_to
      @env["AI_LIMIT_NOTES_TO"].presence || llm_namespace[:limit_notes_to].presence
    end

    private

    def dollars(name, key)
      raw = @env[name].presence || llm_namespace[key].to_s.presence
      return if raw.nil?
      raise ArgumentError, "#{name} must be an amount in dollars, like 5 or 2.50" unless raw.to_s.strip.match?(/\A\d+(\.\d+)?\z/)

      BigDecimal(raw.to_s.strip)
    end

    def llm_namespace
      @credentials[:llm] || {}
    end

    def anthropic_namespace
      @credentials[:anthropic] || {}
    end
  end
end
