# frozen_string_literal: true

module Mcp
  module Tool
    # What the emails_* and brand_* tools share. They work on emails made of
    # blocks, for teams that have such emails or may start one.
    module BlockEmails
      extend ActiveSupport::Concern

      ID = {type: "integer", description: "The campaign's id. An email made of blocks is a campaign, so campaigns_send_test and the other campaigns_* tools take the same id."}.freeze
      # The most an email can be, as in app/javascript/email_blocks/document.js.
      MAX_BYTES = 500_000
      LOOK = {
        colors: {type: "object", description: "By role: primary, accent, ink (text), muted (quiet text), paper, tint, canvas (behind the email), line. Each a hex color like #23408e. Dark mode follows by itself."},
        fonts: {type: "object", description: "heading and body. Georgia, Helvetica and Courier New look the same in every mail app. " \
          "Apple Mail and some others also show these, while Gmail and Outlook show the similar one after \"or\". " \
          "For text and headings: Literata or Georgia, Instrument Sans or Helvetica, Nunito or Helvetica, Courier Prime or Courier New. " \
          "For headings: Fraunces, Zilla Slab, Gloock or Young Serif, or Georgia; Bricolage Grotesque, Gabarito or Big Shoulders Display (narrow), or Helvetica. " \
          "Gloock and Young Serif have one weight and no italic, so give them headingWeight 400."},
        sizes: {type: "object", description: "h1, h2, h3 and body, each 12 to 80."},
        button: {type: "object", description: "radius, size, padV and padH, each 0 to 80."},
        headingWeight: {type: %w[integer null], enum: [400, 700, nil], description: "400 for light headings, 700 for bold ones."}
      }.freeze

      included do
        include Mcp::Tool::SendGuard

        available_to(&:block_emails?)
      end

      private

      def find_email(context, id)
        campaign = context.team.campaigns.find_by!(id: id)
        return campaign if campaign.body_blocks?
        raise Mcp::Tool::ArgumentError, "Campaign #{id} isn't made of blocks. Use campaigns_get and campaigns_update for it."
      end

      # Checked before anything goes to the one process that knows the rules, which
      # every team's saves share.
      def within_size(name, value)
        refuse(["#{name}: must be under #{MAX_BYTES / 1000} KB"]) if JSON.generate(value).bytesize > MAX_BYTES
      end

      # Runs something that asks the block rules, and tells the agent what they said.
      def by_the_rules
        yield
      rescue EmailBlocks::Worker::Unavailable => e
        Rails.logger.error("[mcp] #{self.class.tool_name}: #{e.message}")
        raise Mcp::Tool::ArgumentError, "Nothing was changed. The email rules couldn't be checked just now. Try again in a minute."
      rescue EmailBlocks::Error => e
        refuse(e.problems)
      end

      def refuse(problems)
        raise Mcp::Tool::ArgumentError, "Nothing was changed. #{problems.first(5).join("; ")}"
      end

      # The email as an agent needs it to make an edit.
      def email(campaign)
        {
          id: campaign.id,
          status: campaign.status,
          revision: EmailBlocks::Autosave.revision(campaign),
          subject: campaign.subject.to_s,
          preheader: campaign.preheader.to_s,
          blocks: campaign.body_blocks["blocks"].map { |block| outline(block) },
          changed_from_brand: campaign.body_blocks["theme"].presence
        }.compact
      end

      def outline(block)
        shown = block.reject { |key, value| key.in?(%w[style mobile]) && value.blank? }
        shown["columns"] = block["columns"].map { |column| column.map { |b| outline(b) } } if block["columns"]
        shown
      end

      def order(campaign) = campaign.body_blocks["blocks"].map { |block| "#{block["id"]} #{block["type"]}" }

      # What the email still needs. `worth_fixing` doesn't stop a send.
      def checks(campaign)
        fixes = EmailBlocks.compile(campaign).checks.select { |check| check["level"] == "fix" }
        {
          before_sending: with_fixes(CampaignSendCheck.new(campaign).email_problems),
          worth_fixing: fixes.map { |check| "#{check["title"]}#{" (block #{check["id"]})" if check["id"]}. #{check["detail"]}" }
        }
      rescue EmailBlocks::Error => e
        {before_sending: ["This email couldn't be checked: #{e.message}"], worth_fixing: []}
      end

      # Where a person sees and changes it.
      def editor_url(campaign)
        routes = Rails.application.routes
        return routes.url_helpers.editor_account_campaign_path(campaign) unless routes.default_url_options[:host]
        routes.url_helpers.editor_account_campaign_url(campaign)
      end

      def brand(team)
        kit = team.brand_kit
        {name: kit&.name || team.name, logo_url: kit&.logo_url, logo_dark_url: kit&.logo_dark_url, logo_width: kit&.logo_width, logo_tone: kit&.logo_tone, changed_from_plain: kit&.look.presence || {}}
      end
    end
  end
end
