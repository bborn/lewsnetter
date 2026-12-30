# A team's "AI" page: its own Anthropic key (AI::Key). Admins save, replace and
# remove it. Nobody can read it back, admins neither.
#
# The page is there only where the team has an AI limit, or already has a key
# (AI::Access#own_key_page?).
class Account::AIKeysController < Account::ApplicationController
  before_action :load_team
  before_action(only: %i[update destroy]) { authorize! :manage, @team.ai_key || AI::Key.new(team: @team) }

  # Each one asks Anthropic, and the answer says whether a key works. Per team.
  rate_limit to: 10, within: 1.hour, by: -> { "team-#{@team.id}" }, only: :update, with: -> {
    refuse("That's 10 tries in an hour. Try again later.", :too_many_requests)
  }

  # GET /account/teams/:team_id/ai
  def show
  end

  # PATCH /account/teams/:team_id/ai
  def update
    why = AI::Key.save_for(@team, params.permit(ai_key: :api_key).dig(:ai_key, :api_key))
    return refuse(why) if why

    redirect_to [:account, @team, :ai], notice: "Key saved. Your team's AI runs on it now."
  end

  # DELETE /account/teams/:team_id/ai
  def destroy
    @team.ai_key&.destroy!
    # Without a limit the page was there only for the key.
    page = AI::Access.new(@team.reload).own_key_page? ? [:account, @team, :ai] : [:account, @team]
    redirect_to page, notice: "Key removed."
  end

  private

  def load_team
    @team = current_user.teams.find(params[:team_id])
    @access = AI::Access.new(@team)
    raise ActionController::RoutingError, "Not Found" unless @access.own_key_page?
  end

  def refuse(why, status = :unprocessable_entity)
    @refused = why
    render :show, status: status
  end
end
