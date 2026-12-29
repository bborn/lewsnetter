# frozen_string_literal: true

module Mcp
  module Tools
    module Campaigns
      class Update < Mcp::Tool::Base
        include Mcp::Tools::Serializers
        include Mcp::Tool::SendGuard
        include Mcp::Tool::PictureRule

        tool_name "campaigns_update"

        requires_ability :update, ::Campaign
        description <<~DESC
          Updates an existing campaign. Once a campaign is sending or sent, its subject,
          preheader, body, plain_text_only and template can't change (raises
          ActiveRecord::RecordInvalid); create a new campaign instead. Set plain_text_only: true to send a pure plain-text
          email (body_markdown sent verbatim, no HTML part, template, or tracking).
          Validation errors raise ActiveRecord::RecordInvalid.
          Editing the content, template, segment or sender of a scheduled campaign sets it back
          to draft, so the new version has to be scheduled again with campaigns_schedule; the
          result shows the new status. scheduled_for stays if it is still ahead, but a draft never goes out
          by itself. Changing only scheduled_for keeps a campaign scheduled.
          The subject and preheader of a scheduled email made of blocks can't change here. A person
          takes it off the schedule first.
          warnings names a problem with the campaign's template, such as a missing {{body}}.
          Merge tags go in words and links. A picture's address or a style can't get a new one.
        DESC
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["id"],
          properties: {
            id: {type: "integer"},
            subject: {type: "string"},
            preheader: {type: "string"},
            body_markdown: {type: "string"},
            body_mjml: {type: "string"},
            plain_text_only: {type: "boolean", description: "Send a pure plain-text email (body_markdown sent verbatim, no HTML part). Requires body_markdown."},
            email_template_id: {type: "integer"},
            segment_id: {type: "integer"},
            sender_address_id: {type: "integer"},
            scheduled_for: {type: "string", description: "ISO8601 datetime string"}
          }
        )

        PERMITTED = %w[subject preheader body_markdown body_mjml plain_text_only
          email_template_id segment_id sender_address_id scheduled_for].freeze

        def call(arguments:, context:)
          campaign = context.team.campaigns.find_by!(id: arguments["id"])
          attrs = arguments.slice(*PERMITTED)
          if (sf = attrs.delete("scheduled_for"))
            attrs["scheduled_for"] = begin
              Time.parse(sf)
            rescue ArgumentError
              raise Mcp::Tool::ArgumentError, "scheduled_for must be ISO8601"
            end
          end
          # The lock reads the row again, so an email scheduled a moment ago counts.
          check_pictures(attrs, campaign)
          campaign.with_lock do
            refuse_if_scheduled(campaign, attrs)
            campaign.update!(attrs)
          end
          {campaign: serialize_campaign(campaign), warnings: template_warnings(campaign)}
        end

        private

        # What goes out is what the person saw when they scheduled it, as with emails_edit.
        def refuse_if_scheduled(campaign, attrs)
          return unless campaign.body_blocks? && campaign.scheduled? && attrs.keys.intersect?(Campaign::SENT_CONTENT_ATTRIBUTES)
          raise Mcp::Tool::ArgumentError, "Nothing was changed. This email is scheduled, and its content can only be changed in a draft. A person can take it off the schedule first."
        end
      end
    end
  end
end
