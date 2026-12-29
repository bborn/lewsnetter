# Prepended to bullet_train-billing's Billing::Subscription (see
# config/initializers/billing.rb).
#
# After a declined card a subscription still pays for sending for a while.
# Its team hears about it at once and again shortly before the end.
module Billing::GivesDeclinedCardTime
  GRACE = 14.days
  REMIND_BEFORE = 3.days

  def self.prepended(model)
    model.before_save { self.overdue_since = (status == "overdue") ? overdue_since || Time.current : nil }
    model.after_save :tell_about_declined_card, if: -> { saved_change_to_overdue_since? && overdue_since }
  end

  def pays_for_sending? = active? && !sending_stops_at&.past?

  # Nil unless the card was declined.
  def sending_stops_at = overdue_since && overdue_since + GRACE

  private

  def tell_about_declined_card
    since = overdue_since
    ActiveRecord.after_all_transactions_commit do
      CardDeclinedJob.perform_later(self, since.to_i)
      CardDeclinedJob.set(wait_until: since + GRACE - REMIND_BEFORE).perform_later(self, since.to_i)
    end
  end
end
