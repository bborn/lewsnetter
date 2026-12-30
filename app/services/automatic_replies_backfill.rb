# SES reports an out-of-office answer as a soft bounce, and that is how it was
# kept before Delivery.automatic_reply?. This makes the older rows say what new
# ones do, and lifts the suppressions that automatic replies led to.
#
# Runs on every web boot (app:boot_backfills). There is nothing left to do after
# the first, except for what the previous release wrote while it was being
# replaced. Bounces of a general or unknown kind stay: nobody can tell.
class AutomaticRepliesBackfill
  REASON = "repeated_soft_bounce"

  def self.run
    new.run
  rescue => e
    # The rows are reports of the past. Booting matters more, and the next boot
    # tries again.
    Rails.logger.error("[automatic replies] not corrected: #{e.class}")
    Sentry.capture_exception(e)
    nil
  end

  # What was changed, or nil when there was nothing to do.
  def run
    return unless replies.exists?

    # Together, because the rows are what shows why an address was suppressed.
    Delivery.transaction do
      lifted = Suppression.where(reason: REASON).select { caused_by_replies?(it) }.each(&:destroy!)
      {deliveries: correct_rows, suppressions: lifted.size}
    end
  end

  private

  def replies = Delivery.where(bounce_type: "Transient", bounce_subtype: "AutoReply")

  def correct_rows
    replies.update_all(<<~SQL.squish)
      status = CASE status WHEN 'bounced' THEN 'delivered' ELSE status END,
      delivered_at = COALESCE(delivered_at, bounced_at),
      bounced_at = NULL, bounce_type = NULL, bounce_subtype = NULL
    SQL
  end

  # An address keeps the reason it was first suppressed for. Somebody who
  # bounced for good or complained after that is unsubscribed, and stays.
  def caused_by_replies?(suppression)
    subscribers = Subscriber.where(team_id: suppression.team_id).with_email(suppression.email).to_a
    return false unless subscribers.all? { it.subscribed && it.bounced_at.nil? && it.complained_at.nil? }

    threshold = suppression.note.to_s[/\d+/]&.to_i || Suppression::SOFT_BOUNCE_THRESHOLD
    streaks = subscribers.map { Suppression.recent_deliveries(it, limit: threshold, before: suppression.suppressed_at) }
    streaks.flatten.any? { Delivery.automatic_reply?(it.bounce_type, it.bounce_subtype) } &&
      streaks.none? { Suppression.soft_bounces?(it, threshold) }
  end
end
