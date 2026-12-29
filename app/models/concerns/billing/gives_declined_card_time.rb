# Prepended to bullet_train-billing's Billing::Subscription (see
# config/initializers/billing.rb).
#
# After a declined card a subscription still pays for sending for a while.
# CardDeclinedJob tells its team at once and again shortly before the end.
# That date holds when Stripe gives up on the card and cancels earlier.
module Billing::GivesDeclinedCardTime
  GRACE = 14.days
  REMIND_BEFORE = 3.days

  def self.prepended(model)
    model.before_save do
      if status == "overdue"
        self.overdue_since ||= Time.current
      elsif overdue_since && status != "canceled"
        self.overdue_since = nil
        self.overdue_notices = 0
        # Written even if it looks unchanged: the job may have counted since.
        overdue_notices_will_change!
      end
    end
  end

  def pays_for_sending? = sending_stops_at ? !sending_stops_at.past? : active?

  # Nil unless the card was declined.
  def sending_stops_at = (overdue_since + GRACE if overdue_since && %w[overdue canceled].include?(status))
end
