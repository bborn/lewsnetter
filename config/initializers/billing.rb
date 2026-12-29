# Our rules for the subscription screens that come from the BulletTrain billing
# gems. Each module says what it changes and why.
#
# These hooks run when each class loads. `to_prepare` is too early here:
# Billing::Subscription reads its translations while it loads.
if defined?(BulletTrain::Billing::Stripe)
  Rails.autoloaders.main.on_load("Billing::Subscription") do |model, _path|
    model.prepend(Billing::ClosesCheckoutFirst)
    model.prepend(Billing::GivesDeclinedCardTime)
  end

  Rails.autoloaders.main.on_load("Billing::Stripe::Subscription") do |model, _path|
    model.prepend(Billing::SyncsCheckoutSession)
  end

  Rails.autoloaders.main.on_load("Webhooks::Incoming::StripeWebhook") do |model, _path|
    model.prepend(Billing::ProcessesStripeWebhook)
  end

  Rails.autoloaders.main.on_load("Account::Billing::SubscriptionsController") do |controller, _path|
    controller.prepend(Billing::PermitsPlanChoice)
    controller.prepend(Billing::ExplainsRefusedRemoval)
    controller.prepend(Billing::OneSubscriptionPerTeam)
  end

  Rails.autoloaders.main.on_load("Account::Billing::Stripe::SubscriptionsController") do |controller, _path|
    controller.prepend(Billing::MatchesCheckoutToSubscription)
  end

  # Webhook signatures can only be checked against a configured secret.
  Rails.autoloaders.main.on_load("Webhooks::Incoming::StripeWebhooksController") do |controller, _path|
    controller.before_action(only: :create) do
      head :bad_request if ENV["STRIPE_WEBHOOKS_ENDPOINT_SECRET"].blank?
    end
  end
end
