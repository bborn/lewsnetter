# frozen_string_literal: true

module EmailBlocks
  # What the editor in the browser starts with.
  class EditorPage
    IMAGES = 24

    def initialize(campaign, routes:, brand_editable: false, user: nil, setup: nil)
      @campaign = campaign
      @team = campaign.team
      @routes = routes
      @brand_editable = brand_editable
      @user = user
      @setup = setup
    end

    def as_json(*)
      {
        id: @campaign.id,
        email: self.class.email(@campaign),
        **self.class.plan(@campaign),
        from: self.class.from(@campaign),
        brand: EmailBlocks.brand_for(@team),
        kit: BrandPage.kit(BrandKit.for(@team)),
        people: people.map { |person| person.merge(values: person[:values].slice(*tags)) },
        tags: tags,
        images: images,
        setup: (self.class.setup(@setup) if @setup),
        you: @user&.first_name.presence,
        agent: {ready: access.usable?, allowance: access.notice}.compact,
        maxImageBytes: Campaign::ASSET_MAX_BYTES,
        urls: {
          save: @routes.editor_account_campaign_path(@campaign),
          upload: @routes.upload_asset_account_campaign_path(@campaign),
          people: @routes.editor_people_account_campaign_path(@campaign),
          email: @routes.editor_email_account_campaign_path(@campaign),
          chat: @routes.editor_chat_account_campaign_path(@campaign),
          test: @routes.test_send_account_campaign_path(@campaign),
          variables: @routes.account_team_variables_path(@team, format: :json),
          audience: @routes.edit_account_campaign_path(@campaign),
          campaign: @routes.account_campaign_path(@campaign),
          campaigns: @routes.account_team_campaigns_path(@team),
          address: @routes.account_team_email_sending_path(@team),
          brand: (@routes.account_team_brand_path(@team) if @brand_editable)
        }
      }
    end

    # Real subscribers to look at the email as, then someone we know nothing
    # about, which is where fallbacks show.
    def people
      subscribers = @team.subscribers.subscribed.includes(:company).order(:id).limit(3).to_a
      subscribers = [@campaign.placeholder_preview_subscriber] if subscribers.empty?
      nobody = Subscriber.new(team: @team, email: "someone@example.com", custom_attributes: {})
      subscribers.map { |s| person(s, s.name.presence || s.email) } + [person(nobody, "Someone with no details on file")]
    end

    # The part that is saved, with the version it is.
    def self.email(campaign)
      {
        revision: Autosave.revision(campaign),
        subject: campaign.subject.to_s,
        preheader: campaign.preheader.to_s,
        body_blocks: campaign.body_blocks
      }
    end

    def self.from(campaign) = campaign.sender_address&.then { |sender| sender.name.presence || sender.email }

    # What is left to set up before it can go out. The address isn't in here,
    # because it is one of the checks on the email.
    def self.setup(setup)
      {steps: setup.steps.reject { |step| step.key == :address }.map(&:to_h), test: setup.test?}
    end

    # Whether and when it goes out. Editing a scheduled email makes it a draft
    # again (Campaign), so each save answers with this too.
    def self.plan(campaign)
      {status: campaign.status, scheduledFor: (campaign.scheduled_for&.iso8601 if campaign.scheduled?)}
    end

    private

    def access = @access ||= AI::Access.new(@team)

    # The names of the details this email uses. The page starts with only these,
    # and asks for the rest when someone wants to add one.
    def tags
      @tags ||= [@campaign.subject, @campaign.preheader, @campaign.body_blocks].to_json.scan(/\{\{\s*([\w.]+)/).flatten.uniq
    end

    def person(subscriber, label)
      {label: label, values: CampaignRenderer.new(campaign: @campaign, subscriber: subscriber).printable_variables}
    end

    def images
      return [] unless @campaign.persisted?

      @team.email_images.includes(file_attachment: :blob).order(id: :desc).limit(IMAGES)
        .map { |image| {url: image.public_url, name: image.original_filename.to_s} }
    end
  end
end
