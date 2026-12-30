# Deleting a team without leaving its Stripe subscription running.
module Teams::Deletion
  extend ActiveSupport::Concern

  # After this we call it failed: the job died, or never got a turn.
  TIME_LIMIT = 15.minutes

  included do
    # First, while the billing rows are still there.
    before_destroy(prepend: true) { @billing.reread }
  end

  # Every way of deleting a team ends up here. Stripe keeps charging until told
  # to stop, and our billing rows are the only record of who it charges, so
  # nothing is deleted unless Stripe says it stopped. Not a before_destroy
  # callback: those run inside a transaction, which would lock the database
  # during the calls.
  def destroy
    @billing = Billing::CancelTeamSubscriptions.new(self)
    return false unless cancel_stripe_subscriptions
    close_ai_checkout
    super.tap { |deleted| close_late_checkouts if deleted }
  end

  # Cancelling takes several calls to Stripe, too slow for a web request.
  def delete_later?
    Billing::CancelTeamSubscriptions.new(self).needed?
  end

  # Pages show how it's going (account/teams/_deletion_status).
  def delete_later
    # One update, so two clicks start one job.
    claimed = Team.where(id: id)
      .where("deletion_requested_at IS NULL OR deletion_error IS NOT NULL OR deletion_requested_at <= ?", TIME_LIMIT.ago)
      .update_all(deletion_requested_at: Time.current, deletion_error: nil)
    DeleteTeamJob.perform_later(id) if claimed == 1
    true
  end

  def deleting?
    deletion_requested_at.present? && deletion_error.nil? && deletion_requested_at > TIME_LIMIT.ago
  end

  # A team that's on its way out doesn't count as another team.
  def only_team_of?(user) = (user.teams.to_a - [self]).all?(&:deleting?)

  # Nil after a day, so someone who changed their mind isn't told forever.
  def deletion_failure
    return if deletion_requested_at.nil? || deleting? || deletion_requested_at < 1.day.ago
    deletion_error || I18n.t("account.teams.deletion.failed")
  end

  private

  def cancel_stripe_subscriptions
    @billing.call
    true
  rescue => error
    report_billing_error("not deleted, couldn't cancel its subscription", error)
    permanent = Billing::CancelTeamSubscriptions::PERMANENT_ERRORS.any? { |type| error.is_a?(type) }
    errors.add(:base, permanent ? :subscription_cancel_refused : :subscription_not_cancelled)
    false
  end

  # Not a reason to stop: whoever still pays gets the money back (AI::Purchase).
  def close_ai_checkout
    AI::Purchase.close_for(self)
  rescue => error
    report_billing_error("a checkout for AI may still be open", error)
  end

  # The team is gone, so all we can do about an error is tell ourselves.
  def close_late_checkouts
    @billing.close_late_checkouts
  rescue => error
    report_billing_error("deleted, but a checkout may still be open", error)
  end

  def report_billing_error(what, error)
    Rails.logger.error("[billing] team #{id} #{what}: #{error.class}: #{error.message}")
    Sentry.capture_exception(error)
  end
end
