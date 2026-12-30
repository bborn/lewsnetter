# frozen_string_literal: true

# Cloudflare AI Gateway integration. **Optional and self-contained.**
#
# This initializer is a no-op unless requests go through Cloudflare AI Gateway:
# a gateway `base_url`, or `Llm::Configuration.current.cf_aig_token` (set via
# `credentials.llm.cf_aig_token` or `ENV["CF_AIG_TOKEN"]`). Either way it tells
# the gateway not to store prompts and replies in its logs.
# Operators who don't use Cloudflare AI Gateway can ignore this file entirely;
# Lewsnetter falls back to direct provider calls via the standard ruby_llm
# initializer.
#
# == What it does
#
# With a token, switches the Anthropic provider's request headers from
# the standard `x-api-key: <provider-key>` to Cloudflare's gateway-auth
# pattern: `cf-aig-authorization: Bearer <CF token>`. Pairs with Cloudflare's
# BYOK / Stored Keys feature where the upstream Anthropic key lives in CF and
# is attached on the way out.
#
# == Required configuration (only if you want CF gateway routing)
#
#   credentials.llm.base_url:      https://gateway.ai.cloudflare.com/v1/<account>/<gateway>/anthropic
#   credentials.llm.cf_aig_token:  cfut_...   (from CF dashboard → AI Gateway → API → Authentication)
#
# Then in the CF dashboard, store your Anthropic key under "Stored Keys" tagged
# as the Anthropic provider for that gateway.
#
# == Adapting to a different gateway
#
# OpenRouter, Helicone, LiteLLM, etc. each have their own auth header pattern.
# To support one of those, copy this file, change the header name + value, and
# gate it on a different `Llm::Configuration` field (or just an ENV var).
Rails.application.config.after_initialize do
  config = Llm::Configuration.current
  # Without a gateway URL the token would go straight to the provider.
  next unless config.cloudflare_gateway? && config.provider.in?([:anthropic, :cloudflare])
  next unless defined?(RubyLLM::Providers::Anthropic)

  # RubyLLM won't call a provider without an API key. With a stored key there
  # is none here; the headers below never send this value.
  if config.gateway_holds_key? && config.api_key.blank?
    RubyLLM.configure { |c| c.anthropic_api_key = "stored-in-cloudflare-ai-gateway" }
  end

  RubyLLM::Providers::Anthropic.class_eval do
    provider_headers = instance_method(:headers)

    define_method(:headers) do
      # A team's own key goes straight to Anthropic (AI::Key#context), and our
      # token must not go along. Its settings name no address. That tells them
      # apart even if ours is Anthropic's own.
      next provider_headers.bind_call(self) unless @config.anthropic_api_base == config.base_url

      token = Llm::Configuration.current.cf_aig_token
      headers = if token.present?
        {"cf-aig-authorization" => "Bearer #{token}", "anthropic-version" => "2023-06-01"}
      else
        provider_headers.bind_call(self)
      end
      # Gateway logs would otherwise keep every prompt and reply, subscriber
      # data included. The privacy page says we don't.
      headers.merge("cf-aig-collect-log-payload" => "false")
    end
  end

  Rails.logger.info("[llm] Cloudflare AI Gateway enabled, content logging off")
end
