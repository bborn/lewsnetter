# The block email editor (app/javascript/email_editor), a React page of its
# own. The team's email_builder_enabled switch is for starting an email. One
# that exists always opens.
class Account::Campaigns::EditorsController < Account::ApplicationController
  layout "email_editor"

  before_action :load_campaign, only: [:show, :people, :email, :chat, :start_chat, :update]
  before_action :load_team, only: [:new, :template, :template_email, :create]

  # GET /account/campaigns/:id/editor
  def show
    unless @campaign.body_blocks? && @campaign.content_editable?
      return redirect_to [:account, @campaign], alert: "This email can't be changed in the editor#{" once it's #{@campaign.status}" if @campaign.body_blocks?}."
    end

    @page = EmailBlocks::EditorPage.new(@campaign, routes: self, brand_editable: can?(:update, BrandKit.for(@team)), user: current_user, setup: setup)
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
    render json: {**changed_since(params[:since]), email: EmailBlocks::EditorPage.email(@campaign), brand: EmailBlocks.brand_for(@team), kit: EmailBlocks::BrandPage.kit(BrandKit.for(@team)), setup: EmailBlocks::EditorPage.setup(setup), from: EmailBlocks::EditorPage.from(@campaign)}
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

  # GET /account/teams/:team_id/campaigns/editor/new
  #
  # The templates in the team's brand, its last email, or a blank one.
  def new
    @purpose = params[:purpose].presence_in(EmailBlocks::Library.purposes)
    @sender = params[:for].presence_in(EmailBlocks::Library.senders)
    @templates = EmailBlocks::Library.all.select { |t| [nil, t.purpose].include?(@purpose) && (@sender.nil? || t.for.include?(@sender)) }
    @branded = EmailBlocks.brand_for(@team)[:colors].present?
    @last = last_emails.first
    render layout: "account"
  end

  # GET /account/teams/:team_id/campaigns/editor/templates/:template
  #
  # One template, whole: on a computer and on a phone.
  def template
    @template = find_template
    render layout: "account"
  end

  # GET /account/teams/:team_id/campaigns/editor/templates/:template/email
  #
  # The template as an email from this team, for the frames on both pages.
  def template_email
    template = find_template
    response.headers["X-Frame-Options"] = "SAMEORIGIN"
    response.headers["Content-Security-Policy"] = "sandbox allow-same-origin; frame-ancestors 'self'"
    return unless stale?(etag: [template.id, EmailBlocks::Library.look_key(template, @team)], public: false)
    render html: EmailBlocks::Library.preview(template, @team).html_safe, layout: false
  end

  # POST /account/teams/:team_id/campaigns/editor
  #
  # Starts a new email and opens it: from a `template`, from the email `from`,
  # or blank.
  def create
    campaign = @team.campaigns.new(starting_point)
    authorize! :create, campaign

    # Checked before the save opens a transaction, like Autosave does.
    if params[:template] ? EmailBlocks::Library.start(campaign, find_template) : campaign.valid? && campaign.save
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
      render json: {revision: EmailBlocks::Autosave.revision(@campaign), **EmailBlocks::EditorPage.plan(@campaign), offSchedule: result.was_scheduled_for&.iso8601}
    when :conflict
      render json: {email: EmailBlocks::EditorPage.email(@campaign), **changed_since(params[:revision]), editable: @campaign.content_editable?, **EmailBlocks::EditorPage.plan(@campaign)}, status: :conflict
    else
      render json: {errors: result.messages, locked: !@campaign.content_editable?}, status: :unprocessable_entity
    end
  end

  private

  def load_team
    @team = current_user.teams.find(params[:team_id])
    raise ActionController::RoutingError, "Not Found" unless @team.email_builder_enabled?
    authorize! :create, @team.campaigns.new
  end

  def find_template = EmailBlocks::Library.find(params[:template]) || raise(ActionController::RoutingError, "Not Found")

  def last_emails = @team.campaigns.visible.where.not(body_blocks: nil).order(updated_at: :desc)

  def starting_point
    if params[:from]
      last_emails.find_by!(id: params[:from]).slice(:subject, :preheader, :body_blocks, :sender_address_id)
    elsif params[:template]
      {}
    else
      {body_blocks: EmailBlocks.starter}
    end
  end

  def load_campaign
    @campaign = Campaign.find(params[:id])
    authorize! :update, @campaign
    @team = @campaign.team
    raise ActionController::RoutingError, "Not Found" unless @team.block_emails?
  end

  def setup = CampaignSetup.new(@campaign, routes: self, may: method(:can?))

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
    left = {allowance: AI::Access.new(@team).notice}.compact
    return {id: nil, items: [], running: false, **left} if chat.nil?
    {id: chat.id, items: EmailBlocks::EditorChat.new(chat).items, running: chat.replying?, **left}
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
