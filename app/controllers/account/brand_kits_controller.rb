# A team's brand kit: how its block emails look. A React page
# (app/javascript/brand_kit), behind the team's email_builder_enabled switch.
class Account::BrandKitsController < Account::ApplicationController
  include EmailImageUploads

  layout "email_editor"

  before_action :load_kit

  # GET /account/teams/:team_id/brand
  def show
    @page = EmailBlocks::BrandPage.new(@kit, routes: self)
  end

  # PATCH /account/teams/:team_id/brand (JSON)
  #
  # `lock_version` is the one the page started from, and is missing when there
  # was no kit yet. If someone saved since, nothing changes and the page gets
  # theirs.
  def update
    raise ActiveRecord::StaleObjectError.new(@kit, "update") if @kit.persisted? && params[:lock_version].nil?

    @kit.assign_attributes(kit_params)
    # Checked before the save opens a transaction, because the rules run in Node.
    if @kit.valid? && @kit.save
      render json: {kit: EmailBlocks::BrandPage.kit(@kit)}
    else
      render json: {errors: @kit.errors.full_messages}, status: :unprocessable_entity
    end
  rescue ActiveRecord::StaleObjectError, ActiveRecord::RecordNotUnique
    render json: {kit: EmailBlocks::BrandPage.kit(BrandKit.find_by!(team: @team))}, status: :conflict
  end

  # POST /account/teams/:team_id/brand/picture
  def picture
    render_uploaded_image(@team, max_bytes: Campaign::ASSET_MAX_BYTES)
  end

  private

  def load_kit
    @team = current_user.teams.find(params[:team_id])
    @kit = BrandKit.for(@team)
    authorize! :update, @kit
    raise ActionController::RoutingError, "Not Found" unless @team.email_builder_enabled?
  end

  # The rules in email_blocks check what is inside `look`.
  def kit_params
    given = params.permit(:name, :logo_url, :logo_dark_url, :logo_width, :logo_tone)
    given[:look] = params[:look].to_unsafe_h if params[:look].respond_to?(:to_unsafe_h)
    given[:lock_version] = params[:lock_version].to_i if @kit.persisted?
    given
  end
end
