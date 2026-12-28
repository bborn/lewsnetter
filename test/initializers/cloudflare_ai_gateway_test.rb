# frozen_string_literal: true

require "test_helper"

# Runs the real initializers against a stubbed configuration.
class CloudflareAiGatewayTest < ActiveSupport::TestCase
  GATEWAY = {base_url: "https://gateway.example.com/v1/acct/gw/anthropic", cf_aig_token: "cfut_test"}.freeze
  # In the order Rails loads them.
  INITIALIZERS = %w[cloudflare_ai_gateway ruby_llm].freeze

  setup do
    @current = Llm::Configuration.singleton_class.instance_method(:current)
    @headers = RubyLLM::Providers::Anthropic.instance_method(:headers)
    @saved = %i[anthropic_api_key anthropic_api_base default_model request_timeout context_budget]
      .index_with { |option| RubyLLM.config.public_send(option) }
    RubyLLM.config.anthropic_api_key = nil
  end

  teardown do
    Llm::Configuration.singleton_class.define_method(:current, @current)
    RubyLLM::Providers::Anthropic.define_method(:headers, @headers)
    @saved.each { |option, value| RubyLLM.config.public_send(:"#{option}=", value) }
  end

  test "a gateway with a stored key can call the provider without one here" do
    initialize_llm(GATEWAY)

    provider = RubyLLM::Providers::Anthropic.new(RubyLLM.config)

    assert_equal GATEWAY[:base_url], provider.api_base
    assert_equal "Bearer cfut_test", provider.headers["cf-aig-authorization"]
    refute_includes provider.headers.to_s, RubyLLM.config.anthropic_api_key
  end

  test "the gateway is told not to store prompts and replies" do
    initialize_llm(GATEWAY)

    assert_equal "false", RubyLLM::Providers::Anthropic.new(RubyLLM.config).headers["cf-aig-collect-log-payload"]
  end

  test "a Cloudflare gateway without a token keeps the API key and stores no content" do
    initialize_llm({base_url: "https://gateway.ai.cloudflare.com/v1/acct/gw/anthropic", api_key: "sk-ant-real"})

    headers = RubyLLM::Providers::Anthropic.new(RubyLLM.config).headers

    assert_equal "sk-ant-real", headers["x-api-key"]
    assert_equal "false", headers["cf-aig-collect-log-payload"]
  end

  test "the gateway token is never sent straight to the provider" do
    initialize_llm({cf_aig_token: "cfut_test", api_key: "sk-ant-real"})

    refute_includes RubyLLM::Providers::Anthropic.new(RubyLLM.config).headers.keys, "cf-aig-authorization"
  end

  test "a configured API key is left alone" do
    [INITIALIZERS, INITIALIZERS.reverse].each do |order|
      initialize_llm(GATEWAY.merge(api_key: "sk-ant-real"), order: order)

      assert_equal "sk-ant-real", RubyLLM.config.anthropic_api_key
    end
  end

  test "a token without a gateway URL doesn't make the provider look configured" do
    initialize_llm(GATEWAY.except(:base_url))

    assert_raises(RubyLLM::ConfigurationError) { RubyLLM::Providers::Anthropic.new(RubyLLM.config) }
  end

  private

  def initialize_llm(llm, order: INITIALIZERS)
    Llm::Configuration.singleton_class.define_method(:current) { Llm::Configuration.new(credentials: {llm: llm}, env: {}) }
    order.each { |name| load Rails.root.join("config/initializers/#{name}.rb") }
  end
end
