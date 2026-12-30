# Saves what a source app or an agent sent about somebody. It sends the same
# `subscribed: true` for everybody, over and over, so that never puts back
# somebody who left here: with the unsubscribe link, a complaint, a permanent
# bounce, or because the team took them off. Only the person can come back (a
# sign-up form), or the team for one person (`Subscriber#update_by_hand`).
#
# Somebody the source app itself had sent as `subscribed: false` has no date
# here, and it can still put them back.
module Subscribers::Sync
  # Returns whether they stayed unsubscribed while the caller meant otherwise.
  def self.save!(subscriber, attributes = {})
    subscriber.assign_attributes(attributes)
    wanted = subscriber[:subscribed]
    keep_off(subscriber) if wanted && subscriber.email.present?
    subscriber.save!
    wanted && !subscriber[:subscribed]
  end

  def self.keep_off(subscriber)
    was_off = subscriber.persisted? && !subscriber.subscribed_in_database
    new_address = !subscriber.email.casecmp?(subscriber.email_in_database.to_s)
    return unless was_off || new_address

    rows = Subscriber.where(team_id: subscriber.team_id).with_email(subscriber.email).unsubscribed
    rows = rows.who_left unless new_address
    left = (was_off && subscriber.left?) || rows.exists? ||
      Suppression.for_team_emails(subscriber.team, [subscriber.email]).any?
    return unless left

    subscriber.subscribed = false
    subscriber.unsubscribed_at ||= rows.minimum(:unsubscribed_at)
  end
  private_class_method :keep_off
end
