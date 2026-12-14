class Account::TeamsController < Account::ApplicationController
  include Account::Teams::ControllerBase

  # Bullet Train's destroy ignores the result of @team.destroy, so a blocked
  # delete (restrict_with_error, throw :abort) still reported success.
  def destroy
    respond_to do |format|
      raise RemovingLastTeamException if current_user.one_team?

      if @team.destroy
        format.html { redirect_to account_teams_url, notice: t("account.teams.notifications.destroyed") }
        format.json { head :no_content }
      else
        format.html { redirect_to edit_account_team_url(@team), alert: @team.errors.full_messages.to_sentence }
        format.json { render json: @team.errors, status: :unprocessable_entity }
      end
    rescue RemovingLastTeamException
      message = t("account.teams.notifications.cannot_delete_last_team")
      format.html { redirect_to edit_account_team_url(@team), alert: message }
      format.json { render json: {base: [message]}, status: :unprocessable_entity }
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
