# Prepended to Billing::Stripe::Subscription (see config/initializers/stripe.rb).
module Billing::RemembersCheckoutSessions
  # Keeps every id, not just the newest: an older checkout can still be paid
  # until Stripe closes it. Doesn't change updated_at, so a double click gets
  # the same checkout.
  def remember_checkout_session(session_id)
    with_lock do
      update_columns(checkout_session_ids: checkout_session_ids | [session_id])
    end
  end

  # For one that can't be paid any more. A new updated_at gives the next
  # checkout a new Stripe idempotency key. With the old one, Stripe would answer
  # with this one again. Only once: the second click of a double click must get
  # the same key as the first.
  def forget_checkout_session(session_id)
    with_lock do
      next unless checkout_session_ids.include?(session_id)
      update_columns(checkout_session_ids: checkout_session_ids - [session_id], updated_at: Time.current)
    end
  end
end
