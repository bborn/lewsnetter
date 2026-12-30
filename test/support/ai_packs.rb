require "support/ai_limits"
require "support/fake_stripe"

# A team with an AI limit, on an app that sells packs, and a Stripe to pay at.
module AIPacks
  include AILimits

  PACK = {"AI_PACK_PRICE" => "5", "AI_PACK_AI" => "4", "AI_PACK_CURRENCY" => "usd", "AI_PACK_REFUND_DAYS" => "30"}.freeze

  def self.included(base)
    base.setup do
      @current = Llm::Configuration.singleton_class.instance_method(:current)
      @stripe_env = ENV.to_h.slice("STRIPE_SECRET_KEY")
      ENV["STRIPE_SECRET_KEY"] = "sk_test_unused"
      # Ability leaves this out when no Stripe key was set at boot.
      Ability.include(Billing::AbilitySupport)
      sell
    end
    base.teardown do
      Llm::Configuration.singleton_class.define_method(:current, @current)
      ENV["STRIPE_SECRET_KEY"] = @stripe_env["STRIPE_SECRET_KEY"]
    end
  end

  def sell(**settings)
    env = {"ANTHROPIC_API_KEY" => "test-key", "AI_MONTHLY_LIMIT_PER_TEAM" => "2"}.merge(PACK, settings.transform_keys(&:to_s)).compact
    Llm::Configuration.singleton_class.define_method(:current) { Llm::Configuration.new(credentials: {}, env: env) }
  end

  def checkout(team = @team, email: "a@example.com")
    AI::Purchase.checkout(team, email: email, return_to: ->(purchase) { "https://app.example.test/#{purchase.id}" }, back_to: "https://app.example.test/ai")
  end

  # Buys a pack and pays for it. Returns the purchase and Stripe's payment id.
  def buy(stripe, team = @team)
    checkout(team)
    purchase = team.ai_purchases.unpaid.first
    [purchase, stripe.pay(purchase.checkout_session_id)]
  end

  # What Stripe sends, handled as the app does.
  def event(type, object)
    Webhooks::Incoming::StripeWebhook.new(data: {"type" => type, "data" => {"object" => object.deep_stringify_keys}}).process
  end

  def completed(purchase) = event("checkout.session.completed", {id: purchase.checkout_session_id, mode: "payment", metadata: {ai_purchase: purchase.id.to_s}})

  def balance(team = @team) = AI::Credit.where(team: team).left / 1_000_000.0
end
