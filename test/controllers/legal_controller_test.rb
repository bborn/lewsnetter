require "test_helper"

class LegalControllerTest < ActionDispatch::IntegrationTest
  CHANGED_ENV = %w[STRIPE_SECRET_KEY SENTRY_DSN LEWSNETTER_LEGAL_ENTITY LEWSNETTER_LEGAL_ADDRESS].freeze

  setup do
    @original_env = ENV.to_h.slice(*CHANGED_ENV)
    @current = Llm::Configuration.singleton_class.instance_method(:current)
  end

  teardown do
    CHANGED_ENV.each { |key| ENV[key] = @original_env[key] }
    Llm::Configuration.singleton_class.define_method(:current, @current)
  end

  test "privacy and DPA list the AI provider and gateway when configured" do
    configure_llm(api_key: "sk-ant-test", base_url: "https://gateway.ai.cloudflare.com/v1/a/g/anthropic")

    ["/privacy", "/dpa"].each do |path|
      get path

      assert_match "Anthropic, PBC", response.body
      assert_match "AI Gateway", response.body
    end
  end

  test "privacy says what happens with a team's own AI key, where a team can have one" do
    [[{api_key: "sk-ant-test"}, false], [{api_key: "sk-ant-test", monthly_limit_per_team: "2"}, true]].each do |llm, there|
      configure_llm(llm)
      get "/privacy"
      assert_equal there, response.body.include?("saves its own Anthropic key")
    end

    # An app with no key of its own, and a team that brings one.
    configure_llm({})
    AI::Key.create!(team: create(:team), api_key: "sk-ant-api03-example-key", saved_at: Time.current)
    get "/privacy"
    assert_match "saves its own Anthropic key", response.body
  end

  test "privacy says how long the backups keep a removed key, as litestream.yml does" do
    configure_llm(api_key: "sk-ant-test", monthly_limit_per_team: "2")
    kept = YAML.safe_load_file(Rails.root.join("litestream.yml"))["dbs"].flat_map { |db| db["replicas"].pluck("retention") }.uniq
    get "/privacy"
    days = response.body[/Encrypted copies stay in our database backups until those expire, after (\d+) days/, 1]
    assert_equal ["#{days.to_i * 24}h"], kept
  end

  test "privacy and DPA name no AI provider or error tracker when neither is configured" do
    configure_llm({})
    ENV.delete("SENTRY_DSN")

    ["/privacy", "/dpa"].each do |path|
      get path

      assert_no_match(/Anthropic|AI Gateway|Sentry/, response.body)
    end
  end

  test "privacy points to Cloudflare's addendum when sign-up forms check for bots" do
    get "/privacy"
    assert_no_match(/Turnstile/, response.body)
    ENV.update("TURNSTILE_SITE_KEY" => "site", "TURNSTILE_SECRET_KEY" => "secret")
    get "/privacy"
    assert_select "a[href='https://www.cloudflare.com/turnstile-privacy-policy/']"
    get "/dpa"
    assert_match "Turnstile", response.body
  ensure
    %w[TURNSTILE_SITE_KEY TURNSTILE_SECRET_KEY].each { ENV.delete(it) }
  end

  test "the agreements name the legal company and the titles keep the brand" do
    ENV["LEWSNETTER_LEGAL_ENTITY"] = "Example Holdings LLC"
    ENV["LEWSNETTER_LEGAL_ADDRESS"] = "1 Example Street"

    ["/terms", "/privacy", "/dpa"].each do |path|
      get path

      assert_select "title", /Lewsnetter/
      assert_select "title", {text: /Example Holdings/, count: 0}
      assert_match "Example Holdings LLC", response.body
      assert_match "1 Example Street", response.body
    end
  end

  test "the error tracker's region follows the DSN" do
    ENV["SENTRY_DSN"] = "https://key@o1.ingest.de.sentry.io/2"

    get "/privacy"

    assert_match(/Sentry\)<\/td><td>[^<]+<\/td><td>European Union/, response.body)
  end

  test "privacy and DPA do not claim subscriber names are encrypted" do
    ["/privacy", "/dpa"].each do |path|
      get path

      assert_response :ok
      assert_no_match(/email \+ name|name \(encrypted|Name<\/strong> — encrypted/, response.body)
    end
  end

  test "terms describe the paid plan when billing is configured" do
    ENV["STRIPE_SECRET_KEY"] = "sk_test_placeholder"

    get "/terms"

    assert_match "The hosted Service is a paid service", response.body
    assert_no_match(/free during a public beta|free beta/, response.body)
    get "/privacy"
    assert_match "Stripe payment notifications: contents deleted after #{Billing::ClearsStripeMessages::KEPT_FOR.in_days.to_i} days.", response.body
  end

  test "terms do not claim a charge when billing is off" do
    ENV.delete("STRIPE_SECRET_KEY")

    get "/terms"

    assert_match "This instance does not charge", response.body
    get "/privacy"
    assert_no_match(/Stripe payment notifications/, response.body)
  end

  private

  def configure_llm(llm)
    Llm::Configuration.singleton_class.define_method(:current) { Llm::Configuration.new(credentials: {llm: llm}, env: {}) }
  end
end
