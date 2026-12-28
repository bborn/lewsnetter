if defined?(Stripe)
  Stripe.api_key = ENV["STRIPE_SECRET_KEY"]

  # Give up before the proxy does (30 seconds), so that when Stripe hangs the
  # person sees our message. The gem's defaults can take minutes.
  Stripe.open_timeout = 5
  Stripe.read_timeout = 10
  Stripe.max_network_retries = 1

  # bullet_train-billing-stripe lets Stripe::SignatureVerificationError escape,
  # so a delivery signed with another endpoint's secret (or no signature) is a
  # 500 and a Sentry alert. Answer 400 instead; nothing is stored or processed.
  Rails.application.config.to_prepare do
    Webhooks::Incoming::StripeWebhooksController.rescue_from(Stripe::SignatureVerificationError) do |error|
      Rails.logger.warn("[stripe] rejected webhook: #{error.message}")
      head :bad_request
    end

    Webhooks::Incoming::StripeWebhook.prepend(Billing::IgnoresDeletedTeams)

    # The gem charges whatever price_id the form posted, or the one saved on a
    # checkout started before a price change. Only the price on sale is for sale.
    Billing::Stripe::Subscription.prepend(Billing::ChargesHostedPrice)
    Account::Billing::Stripe::SubscriptionsController.before_action(only: :checkout) do
      @subscription.use_hosted_price!
    end
  end
end
