# Prepended to Webhooks::Incoming::StripeWebhook (see config/initializers/stripe.rb).
#
# A message from Stripe holds a person's name, address and part of their card.
# After a while only its id, type and date stay (ClearStripeMessagesJob).
module Billing::ClearsStripeMessages
  KEPT_FOR = 30.days
  AT_ONCE = 100

  def self.prepended(model)
    model.extend WipesOldBytes
    model.extend ClassMethods
    # A new message can move older ones in the file.
    model.around_create ->(_, create) { model.wiping(&create) }
  end

  module ClassMethods
    # Also the ones that couldn't be handled. Stripe itself forgets them after
    # 30 days.
    def clear_old
      where(created_at: ...KEPT_FOR.ago).where("json_extract(data, '$.data') IS NOT NULL").in_batches(of: AT_ONCE) do |messages|
        wiping do
          messages.update_all("data = json_object('id', json_extract(data, '$.id'), 'type', json_extract(data, '$.type'), 'created', json_extract(data, '$.created'))")
        end
      end
    end
  end

  # Writes the whole row again, in another place.
  def mark_processed = self.class.wiping { super }
end
