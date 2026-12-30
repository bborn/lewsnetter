# Prepended to bullet_train-billing-stripe's
# Webhooks::Incoming::StripeWebhooksController (see config/initializers/stripe.rb).
module Billing::StoresOwnStripeMessages
  def create
    # Raises when it isn't from Stripe. The gem's own check comes after this.
    ::Stripe::Webhook.construct_event(request.raw_post, request.env["HTTP_STRIPE_SIGNATURE"], ENV["STRIPE_WEBHOOKS_ENDPOINT_SECRET"])
    message = Webhooks::Incoming::StripeWebhook.new(data: JSON.parse(request.raw_post))
    return super if message.about_us?

    Rails.logger.info("[stripe] skipped #{message.type} #{message.data["id"]}: not about us")
    head :ok
  end
end
