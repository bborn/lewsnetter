# Prepended to Billing::Stripe::Subscription (see config/initializers/stripe.rb).
module Billing::RemembersCheckoutSessions
  # Keeps every id, not just the newest: an older checkout can still be paid
  # until Stripe closes it. Doesn't change updated_at, which would open a new
  # checkout on every click.
  def remember_checkout_session(session_id)
    with_lock do
      update_columns(checkout_session_ids: checkout_session_ids | [session_id])
    end
  end
end
