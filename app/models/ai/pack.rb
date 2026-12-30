# frozen_string_literal: true

module AI
  # The extra AI a team with a limit can buy. Whoever runs the app sets what it
  # costs and holds (AI_PACK_ settings, Llm::Configuration#ai_pack). Nothing is
  # for sale until they do, and Stripe is set up.
  #
  # `price` is in `currency`. `ai` is dollars of calls to the model at list price,
  # like the limits. `refund_days` is how long an unused pack can be given back.
  # `monthly_max` is the most a team can spend on packs in a month; nil for no most.
  Pack = Data.define(:price, :ai, :currency, :refund_days, :monthly_max) do
    def self.for_sale = (Llm::Configuration.current.ai_pack if stripe?)

    # billing_enabled? is also true with Paddle alone.
    def self.stripe? = billing_enabled? && ENV["STRIPE_SECRET_KEY"].present?

    # "$5", "$2.50", "CHF 5"
    def self.money(cents, currency)
      unit = {"usd" => "$", "eur" => "€", "gbp" => "£"}[currency] || "#{currency.upcase} "
      ActiveSupport::NumberHelper.number_to_currency(cents / 100.0, unit: unit, precision: (cents % 100).zero? ? 0 : 2)
    end

    def price_cents = (price * 100).to_i

    def ai_micros = Allowance.micros(ai)

    def price_text = self.class.money(price_cents, currency)

    # What a purchase has to match to still be for this pack.
    def terms = {price_cents: price_cents, currency: currency, ai_micros: ai_micros}
  end
end
