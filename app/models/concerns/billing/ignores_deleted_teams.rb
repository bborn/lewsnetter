# Prepended to Webhooks::Incoming::StripeWebhook (see config/initializers/stripe.rb).
module Billing::IgnoresDeletedTeams
  # Deleting a team cancels its subscription, and Stripe reports that back after
  # our row is gone. The gem would raise on the missing row. News of any other
  # subscription we don't know still raises: someone may be paying for nothing.
  def process
    return if type.to_s.start_with?("customer.subscription.") && topic.nil? &&
      Billing::CancelTeamSubscriptions::ENDED.include?(subscription_status)
    super
  end
end
