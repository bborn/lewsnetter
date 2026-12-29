# A team with a subscription that can still charge keeps at least one admin who
# can look after it. Covers leaving, being removed, being demoted, moving to
# another team and deleting the membership. Deleting the account has the same
# rule (Users::Deletion).
#
# Bullet Train's own rule for the last admin comes first, and doesn't change.
# This one counts people who can look after billing (Teams::Subscribed).
module Memberships::KeepsBillingAdmin
  extend ActiveSupport::Concern

  # Raised and not a validation, so the controllers can show its message.
  class Refused < StandardError; end

  included do
    # Again in the transaction: another admin may have left in the meantime.
    before_update :recheck_billing_admin, if: :may_stop_managing?
    before_destroy :recheck_billing_admin, prepend: true, unless: :destroyed_by_association
  end

  def save(**)
    check_billing_admin if may_stop_managing?
    super
  end

  def save!(**)
    check_billing_admin if may_stop_managing?
    super
  end

  # Rails does both in one transaction, and Stripe has to be asked before it.
  def update(attributes)
    assign_attributes(attributes)
    save
  end

  def update!(attributes)
    assign_attributes(attributes)
    save!
  end

  # Deleting the account or the whole team has its own check.
  def destroy
    check_billing_admin unless destroyed_by_association
    super
  rescue Refused => refused
    errors.add(:base, refused.message)
    false
  end

  private

  def may_stop_managing?
    persisted? && (team_id_changed? || !user_id || !admin?)
  end

  # As saved, before the change. Nil unless it's the only one.
  def only_billing_admin
    saved = Membership.find_by(id: id)
    saved if saved && saved.team.billing_admins == [saved]
  end

  # Asks Stripe, so inside a transaction it refuses.
  def check_billing_admin
    @checked = nil
    saved = only_billing_admin or return
    billing = Billing::CancelTeamSubscriptions.new(saved.team)
    billing.close_checkouts
    @checked = billing
  rescue Billing::CancelTeamSubscriptions::StillCharging
    refuse(:only_admin_of_paying_team, name: saved.name, team: saved.team.name)
  rescue => error
    Rails.logger.error("[billing] membership #{id} not changed, couldn't check its team: #{error.class}: #{error.message}")
    Sentry.capture_exception(error)
    refuse(:billing_not_checked)
  end

  def recheck_billing_admin
    saved = only_billing_admin or return
    refuse(:billing_not_checked) if @checked ? @checked.changed? : Billing::CancelTeamSubscriptions.new(saved.team).needed?
  end

  def refuse(reason, **)
    raise Refused, errors.generate_message(:base, reason, **)
  end
end
