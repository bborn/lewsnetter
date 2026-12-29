class Account::TeamsController < Account::ApplicationController
  include Account::Teams::ControllerBase

  # With one team, Bullet Train goes to that team's page. That one is gone once
  # the delete has finished, so wait for it here.
  def index
    return super unless current_team.deleting? || current_team.deletion_failure
    @team = current_team # for the breadcrumbs
  end

  # Bullet Train's destroy ignores the result of @team.destroy, so a blocked
  # delete (restrict_with_error, throw :abort) still reported success. And it
  # never deletes someone's only team. Here they can, if they say they know it
  # is (`only_team`): afterwards their account has no team (Teams::Deletion).
  def destroy
    respond_to do |format|
      raise RemovingLastTeamException if @team.only_team_of?(current_user) && !ActiveModel::Type::Boolean.new.cast(params[:only_team])

      if @team.delete_later?
        @team.delete_later
        format.html { redirect_to account_teams_url, notice: t("account.teams.deletion.in_progress") }
        format.json { render json: {message: t("account.teams.deletion.in_progress")}, status: :accepted }
      elsif @team.destroy
        format.html { redirect_to current_user.teams.exists? ? account_teams_url : new_account_team_url, notice: t("account.teams.notifications.destroyed") }
        format.json { head :no_content }
      else
        format.html { redirect_to edit_account_team_url(@team), alert: @team.errors.full_messages.to_sentence }
        format.json { render json: @team.errors, status: :unprocessable_entity }
      end
    rescue RemovingLastTeamException
      format.html { redirect_to edit_account_team_url(@team), alert: t("account.teams.deletion.only_team") }
      format.json { render json: {base: [t("account.teams.deletion.only_team_json")]}, status: :unprocessable_entity }
    end
  end

  private

  def permitted_fields
    [
      :marketing_send_gap_hours,
      # 🚅 super scaffolding will insert new fields above this line.
    ]
  end

  def permitted_arrays
    {
      # 🚅 super scaffolding will insert new arrays above this line.
    }
  end

  def process_params(strong_params)
    # 🚅 super scaffolding will insert processing for new fields above this line.
    strong_params
  end
end
