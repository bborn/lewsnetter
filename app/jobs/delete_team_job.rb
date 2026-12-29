# Deletes a team that has Stripe billing. See Teams::Deletion.
class DeleteTeamJob < ApplicationJob
  queue_as :default

  def perform(team_id)
    team = Team.find_by(id: team_id)
    # Waited too long: the person has been told it failed, so don't surprise them.
    return unless team&.deleting?

    failed(team_id, team.errors.full_messages.to_sentence.presence) unless team.destroy
  rescue
    failed(team_id)
    raise
  end

  private

  def failed(team_id, reason = nil)
    Team.where(id: team_id).update_all(deletion_error: reason || I18n.t("account.teams.deletion.failed"))
  end
end
