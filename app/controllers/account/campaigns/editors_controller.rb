# The block email editor (app/javascript/email_editor), a React page of its
# own. Behind the team's email_builder_enabled switch.
class Account::Campaigns::EditorsController < Account::ApplicationController
  layout "email_editor"

  before_action :load_campaign, only: [:show, :people, :update]

  # GET /account/campaigns/:id/editor
  def show
    unless @campaign.body_blocks? && @campaign.content_editable?
      return redirect_to [:account, @campaign], alert: "This email can't be changed in the editor#{" once it's #{@campaign.status}" if @campaign.body_blocks?}."
    end

    @page = EmailBlocks::EditorPage.new(@campaign, routes: self, brand_editable: can?(:update, BrandKit.for(@team)))
  end

  # GET /account/campaigns/:id/editor/people (JSON)
  #
  # The people to view the email as, with every detail a tag can use.
  def people
    render json: {people: EmailBlocks::EditorPage.new(@campaign, routes: self).people}
  end

  # POST /account/teams/:team_id/campaigns/editor
  #
  # Starts a new email and opens it.
  def create
    @team = current_user.teams.find(params[:team_id])
    require_builder!
    campaign = @team.campaigns.new(body_blocks: EmailBlocks.starter)
    authorize! :create, campaign

    # Checked before the save opens a transaction, like Autosave does.
    if campaign.valid? && campaign.save
      redirect_to editor_account_campaign_path(campaign)
    else
      redirect_to [:account, @team, :campaigns], alert: campaign.errors.full_messages.to_sentence
    end
  end

  # PATCH /account/campaigns/:id/editor (JSON)
  def update
    result = EmailBlocks::Autosave.new(@campaign, whodunnit: user_for_paper_trail).save(content, revision: params[:revision].to_s)

    case result.state
    when :saved
      render json: {revision: EmailBlocks::Autosave.revision(@campaign), **EmailBlocks::EditorPage.plan(@campaign)}
    when :conflict
      render json: {email: EmailBlocks::EditorPage.email(@campaign), by: last_editor, editable: @campaign.content_editable?, **EmailBlocks::EditorPage.plan(@campaign)}, status: :conflict
    else
      render json: {errors: result.messages, locked: !@campaign.content_editable?}, status: :unprocessable_entity
    end
  end

  private

  def load_campaign
    @campaign = Campaign.find(params[:id])
    authorize! :update, @campaign
    @team = @campaign.team
    require_builder!
  end

  def require_builder!
    raise ActionController::RoutingError, "Not Found" unless @team.email_builder_enabled?
  end

  # `subject` and `preheader` are text; the rules in email_blocks check the rest.
  def content
    blocks = params[:body_blocks]
    {
      "subject" => params[:subject].to_s,
      "preheader" => params[:preheader].to_s,
      "body_blocks" => blocks.respond_to?(:to_unsafe_h) ? blocks.to_unsafe_h : {}
    }
  end

  def last_editor
    id = @campaign.versions.last&.whodunnit
    return if id.blank?
    (id.to_s == current_user.id.to_s) ? "you" : User.find_by(id: id)&.name
  end
end
