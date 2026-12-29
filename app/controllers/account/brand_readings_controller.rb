# Reads a team's website to suggest a brand kit. The page starts a reading, then
# asks until it's done. Whatever went wrong, the answer is the same few words:
# what we could or couldn't reach says something about our own network.
class Account::BrandReadingsController < Account::ApplicationController
  LIMIT = 10

  before_action :load_team

  rate_limit to: LIMIT, within: 1.hour, by: -> { "team-#{@team.id}" }, only: :create, with: -> {
    render json: {error: "That’s a lot of websites. Try again in an hour."}, status: :too_many_requests
  }

  # POST /account/teams/:team_id/brand/readings (JSON)
  def create
    reading = BrandReading.start(@team, params[:website].to_s)
    if reading.persisted?
      render json: {url: account_team_brand_reading_path(@team, reading.id)}, status: :accepted
    else
      render json: {error: "That doesn’t look like a website. Try example.com."}, status: :unprocessable_entity
    end
  end

  # GET /account/teams/:team_id/brand/readings/:id (JSON)
  def show
    reading = @team.brand_readings.find_by!(id: params[:id])
    if reading.failed?
      render json: {status: "failed", error: "We couldn’t read that website. Check the address, or set your brand by hand."}
    else
      render json: {status: reading.status, result: reading.result}
    end
  end

  private

  def load_team
    @team = current_user.teams.find(params[:team_id])
    authorize! :update, BrandKit.for(@team)
    raise ActionController::RoutingError, "Not Found" unless @team.email_builder_enabled?
  end
end
