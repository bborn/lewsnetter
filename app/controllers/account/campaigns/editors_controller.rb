# The block email editor (app/javascript/email_editor), a React page of its
# own. Behind the team's email_builder_enabled switch.
class Account::Campaigns::EditorsController < Account::ApplicationController
  layout "email_editor"

  before_action :load_campaign, only: [:show, :people, :email, :chat, :start_chat, :accept_picture, :update]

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

  # GET /account/campaigns/:id/editor/email (JSON)
  #
  # The email and the brand as saved, for an editor told that an agent changed
  # them. `since` is the version it has.
  def email
    render json: {**changed_since(params[:since]), email: EmailBlocks::EditorPage.email(@campaign), brand: EmailBlocks.brand_for(@team), kit: EmailBlocks::BrandPage.kit(BrandKit.for(@team))}
  end

  # GET /account/campaigns/:id/editor/chat (JSON)
  def chat
    render json: chat_json(EmailBlocks::EditorChat.latest(@campaign, current_user))
  end

  # POST /account/campaigns/:id/editor/chat (JSON)
  #
  # A new conversation. The last one stays, but the panel shows only the newest.
  def start_chat
    chat = @campaign.chats.new(team: @team, user: current_user)
    authorize! :create, chat
    chat.save!
    render json: chat_json(chat), status: :created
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

  # POST /account/campaigns/:id/editor/picture (JSON)
  #
  # Someone pressed Use it on a picture that was waiting, or put one in the
  # email themselves. The only way an address from outside is accepted.
  def accept_picture
    picture = AcceptedPicture.accept(@campaign, params[:address].to_s, user: current_user)
    head(picture.persisted? ? :no_content : :unprocessable_entity)
  end

  # PATCH /account/campaigns/:id/editor (JSON)
  def update
    result = EmailBlocks::Autosave.new(@campaign, whodunnit: user_for_paper_trail).save(content, revision: params[:revision].to_s)

    case result.state
    when :saved
      render json: {revision: EmailBlocks::Autosave.revision(@campaign), **EmailBlocks::EditorPage.pictures(@campaign), **EmailBlocks::EditorPage.plan(@campaign), offSchedule: result.was_scheduled_for&.iso8601}
    when :conflict
      render json: {email: EmailBlocks::EditorPage.email(@campaign), **changed_since(params[:revision]), editable: @campaign.content_editable?, **EmailBlocks::EditorPage.plan(@campaign)}, status: :conflict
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

  def chat_json(chat)
    return {id: nil, items: [], running: false} if chat.nil?
    {id: chat.id, items: EmailBlocks::EditorChat.new(chat).items, running: chat.running?}
  end

  # Who changed the email since the version an editor has. `agent` only when
  # nobody but agents did: a person's work is never replaced without asking.
  def changed_since(revision)
    ids = EmailBlocks::Autosave.changed_by(@campaign, since: revision.to_s)
    people = (ids || @campaign.versions.reorder(id: :desc).limit(1).pluck(:whodunnit)).compact_blank.map(&:to_s)
    # A colleague is named before the same person in another tab.
    id = people.find { |person| person != current_user.id.to_s } || people.first
    {agent: ids.present? && people.empty?, by: (id == current_user.id.to_s) ? "you" : User.find_by(id: id)&.name}
  end
end
