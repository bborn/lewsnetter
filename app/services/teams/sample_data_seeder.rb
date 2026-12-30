# frozen_string_literal: true

module Teams
  # Seeds a brand-new team with enough data to be interesting on day one:
  # 5 demo subscribers with varied custom_attributes (so the segment
  # builder has something to play with), 1 email template, and 1 draft
  # campaign. Fired by the after_create callback on Team.
  #
  # Idempotent: re-running on a team that already has subscribers OR
  # campaigns is a no-op. Skippable globally via LEWSNETTER_SKIP_SEEDING=true
  # so the test suite + import jobs don't get polluted.
  class SampleDataSeeder
    def self.call(team)
      new(team).call
    end

    def initialize(team)
      @team = team
    end

    def call
      return if ENV["LEWSNETTER_SKIP_SEEDING"] == "true"
      return if @team.subscribers.any? || @team.campaigns.any?

      # Checked before the transaction, because the rules for blocks run in Node.
      @email = sample_email if @team.email_builder_enabled?

      ActiveRecord::Base.transaction do
        seed_subscribers
        template = seed_email_template
        seed_campaign(template)
      end
    rescue => e
      # Seeding is best-effort decoration; never break account creation
      # if a sample row fails to insert.
      Rails.logger.warn("[SampleDataSeeder] team=#{@team.id} failed: #{e.class}: #{e.message}")
    end

    private

    SAMPLE_SUBSCRIBERS = [
      {email: "alice.demo@example.com", name: "Alice Demo", external_id: "demo-1",
       attrs: {"plan" => "growth", "tenant_type" => "brand", "tabs_enabled" => "billing,reports,influencer_hub"}},
      {email: "bob.demo@example.com", name: "Bob Demo", external_id: "demo-2",
       attrs: {"plan" => "starter", "tenant_type" => "brand", "tabs_enabled" => "billing,reports"}},
      {email: "carol.demo@example.com", name: "Carol Demo", external_id: "demo-3",
       attrs: {"plan" => "enterprise", "tenant_type" => "brand", "tabs_enabled" => "billing,reports,influencer_hub,events"}},
      {email: "dave.demo@example.com", name: "Dave Demo", external_id: "demo-4",
       attrs: {"plan" => "free", "tenant_type" => "events"}},
      {email: "eve.demo@example.com", name: "Eve Demo", external_id: "demo-5",
       attrs: {"plan" => "growth", "tenant_type" => "talent_manager"}}
    ].freeze

    SUBJECT = -> { "Hello from #{Brand.name} 👋" }
    PREHEADER = "A sample campaign to get you started."

    def seed_subscribers
      SAMPLE_SUBSCRIBERS.each do |row|
        @team.subscribers.create!(
          email: row[:email],
          name: row[:name],
          external_id: row[:external_id],
          subscribed: true,
          custom_attributes: row[:attrs]
        )
      end
    end

    def seed_email_template
      @team.email_templates.create!(
        name: SampleTemplate::NAME,
        mjml_body: SampleTemplate::MJML
      )
    end

    # The sample as the team will make its own emails. Nil when it can't be
    # checked just now: then the team gets the Markdown one.
    def sample_email
      doc = EmailBlocks.starter
      words = {
        "heading" => "Welcome, {{ first_name | default: \"friend\" }}.",
        "text" => "<p>This is a sample email. Click any part to change it. The name above comes from each reader’s details, and so can anything else you know about them.</p>"
      }
      doc["blocks"].reject! { |block| block["type"] == "button" }
      doc["blocks"].each { |block| block["props"]["text"] = words[block["type"]] if words.key?(block["type"]) }
      email = Campaign.new(team: @team, body_blocks: doc, subject: SUBJECT.call, preheader: PREHEADER)
      email if email.valid?
    end

    def seed_campaign(template)
      return @email.save! if @email

      @team.campaigns.create!(
        email_template: template,
        subject: SUBJECT.call,
        preheader: PREHEADER,
        body_markdown: sample_markdown,
        status: "draft"
      )
    end

    def sample_markdown
      <<~MD
        ## Welcome, {{ first_name | default: "friend" }}.

        This is a sample campaign — edit it however you like. The body uses Liquid for personalization, so any attribute you push from your source app is available here.
      MD
    end
  end
end
