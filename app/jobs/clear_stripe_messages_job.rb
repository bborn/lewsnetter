# Every night (config/recurring.yml). See Billing::ClearsStripeMessages.
class ClearStripeMessagesJob < ApplicationJob
  queue_as :default

  def perform = Webhooks::Incoming::StripeWebhook.clear_old
end
