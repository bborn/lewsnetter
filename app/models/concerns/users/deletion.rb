# Asks Stripe about the teams someone is the only admin of, before their account
# is deleted.
module Users::Deletion
  extend ActiveSupport::Concern

  included do
    # Another admin may have left, or a checkout may have been opened, while
    # Stripe was answering.
    before_destroy(prepend: true) do
      if (only_admin_teams - @billing.keys).any? || @billing.values.any?(&:changed?)
        errors.add(:base, :billing_not_checked)
        throw :abort
      end
    end
  end

  # Every way of deleting an account ends up here. An override and not a
  # callback for the same reason as Teams::Deletion: Stripe is asked first,
  # outside the transaction.
  def destroy
    @billing = only_admin_teams.index_with { |team| Billing::CancelTeamSubscriptions.new(team) }
    deadline = Billing::CancelTeamSubscriptions.now + Billing::CancelTeamSubscriptions::WEB_TIME_LIMIT
    return false unless @billing.all? { |team, billing| not_charging?(team, billing, deadline) }
    super
  end

  private

  def only_admin_teams
    Team.where(id: memberships.reload.map(&:team_id)).select { |team| team.billing_admins.map(&:user_id).uniq == [id] }
  end

  def not_charging?(team, billing, deadline)
    billing.close_checkouts(deadline:)
    true
  rescue Billing::CancelTeamSubscriptions::StillCharging
    others = team.memberships.current.where(platform_agent: [false, nil]).where.not(user_id: id).exists?
    errors.add(:base, others ? :only_admin_of_shared_paying_team : :only_admin_of_paying_team, team: team.name)
    false
  rescue => error
    Rails.logger.error("[billing] user #{id} not deleted, couldn't check team #{team.id}: #{error.class}: #{error.message}")
    Sentry.capture_exception(error)
    errors.add(:base, :billing_not_checked)
    false
  end
end
