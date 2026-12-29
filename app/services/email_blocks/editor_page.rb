# frozen_string_literal: true

module EmailBlocks
  # What the editor in the browser starts with.
  class EditorPage
    IMAGES = 24

    def initialize(campaign, routes:, brand_editable: false)
      @campaign = campaign
      @team = campaign.team
      @routes = routes
      @brand_editable = brand_editable
    end

    def as_json(*)
      {
        id: @campaign.id,
        email: self.class.email(@campaign),
        **self.class.plan(@campaign),
        from: @campaign.sender_address&.then { |sender| sender.name.presence || sender.email },
        brand: EmailBlocks.brand_for(@team),
        kit: BrandPage.kit(BrandKit.for(@team)),
        people: people.map { |person| person.merge(values: person[:values].slice(*tags)) },
        tags: tags,
        images: images,
        agent: {ready: Llm::Configuration.current.usable?},
        maxImageBytes: Campaign::ASSET_MAX_BYTES,
        urls: {
          save: @routes.editor_account_campaign_path(@campaign),
          upload: @routes.upload_asset_account_campaign_path(@campaign),
          people: @routes.editor_people_account_campaign_path(@campaign),
          email: @routes.editor_email_account_campaign_path(@campaign),
          picture: @routes.editor_picture_account_campaign_path(@campaign),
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
        body_blocks: campaign.body_blocks,
        **pictures(campaign)
      }
    end

    # The pictures in it the editor may load, and the ones it can't because the
    # email changes their address. It keeps a gray box for all others.
    def self.pictures(campaign)
      {pictures: EmailBlocks.pictures(campaign.body_blocks) - EmailBlocks.waiting_pictures(campaign), held: EmailBlocks.held_pictures(campaign)}
    end

    # Whether and when it goes out. Editing a scheduled email makes it a draft
    # again (Campaign), so each save answers with this too.
    def self.plan(campaign)
      {status: campaign.status, scheduledFor: (campaign.scheduled_for&.iso8601 if campaign.scheduled?)}
    end

    private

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
