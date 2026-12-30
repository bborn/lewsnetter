if defined?(Stripe)
  Stripe.api_key = ENV["STRIPE_SECRET_KEY"]

  # The gem's defaults can wait minutes for a Stripe that hangs. Ruby itself
  # repeats a GET or DELETE once, so this is at most 20 seconds for one call.
  Stripe.open_timeout = 5
  Stripe.read_timeout = 10
  Stripe.max_network_retries = 0

  # bullet_train-billing-stripe lets Stripe::SignatureVerificationError escape,
  # so a delivery signed with another endpoint's secret (or no signature) is a
  # 500 and a Sentry alert. Answer 400 instead; nothing is stored or processed.
  Rails.application.config.to_prepare do
    Webhooks::Incoming::StripeWebhooksController.rescue_from(Stripe::SignatureVerificationError) do |error|
      Rails.logger.warn("[stripe] rejected webhook: #{error.message}")
      head :bad_request
    end

    Webhooks::Incoming::StripeWebhooksController.prepend(Billing::StoresOwnStripeMessages)

    Webhooks::Incoming::StripeWebhook.prepend(Billing::KnowsOwnStripeMessages)
    Webhooks::Incoming::StripeWebhook.prepend(Billing::ChecksUnknownSubscriptions)
    Webhooks::Incoming::StripeWebhook.prepend(Billing::ClearsStripeMessages)
    Webhooks::Incoming::StripeWebhook.prepend(AI::PurchaseEvents)

    # The gem charges whatever price_id the form posted, or the one saved on a
    # checkout started before a price change. Only the price on sale is for sale.
    Billing::Stripe::Subscription.prepend(Billing::ChargesHostedPrice)
    Billing::Stripe::Subscription.prepend(Billing::RemembersCheckoutSessions)
    Account::Billing::Stripe::SubscriptionsController.prepend(Billing::SavesCheckoutSession)
    Account::Billing::Stripe::SubscriptionsController.before_action(only: :checkout) do
      @subscription.use_hosted_price!
    end
  end
end
