# frozen_string_literal: true

module Mcp
  module Tools
    module Campaigns
      class Create < Mcp::Tool::Base
        include Mcp::Tools::Serializers
        include Mcp::Tool::SendGuard
        include Mcp::Tool::PictureRule

        tool_name "campaigns_create"

        requires_ability :create, ::Campaign
        description <<~DESC
          Creates a new campaign (status defaults to "draft"). Requires a subject.
          Provide body_markdown, body_mjml, or an email_template_id with body content —
          at least one body source is required. Set plain_text_only: true to send a
          pure plain-text email: body_markdown is sent verbatim as the text body with
          no HTML part, template, or tracking. Raises ActiveRecord::RecordInvalid on
          validation failure. A campaign needs a sender_address_id (see sender_addresses_list)
          before it can be sent or scheduled.
          warnings names a problem with the campaign's template, such as a missing {{body}}.
          Merge tags go in words and links. A picture's address or a style can't have one.
        DESC
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["subject"],
          properties: {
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
          attrs = arguments.slice(*PERMITTED)
          attrs["status"] = "draft"
          if (sf = attrs.delete("scheduled_for"))
            attrs["scheduled_for"] = begin
              Time.parse(sf)
            rescue ArgumentError
              raise Mcp::Tool::ArgumentError, "scheduled_for must be ISO8601"
            end
          end
          check_pictures(attrs)
          campaign = context.team.campaigns.create!(attrs)
          {campaign: serialize_campaign(campaign), warnings: template_warnings(campaign)}
        end
      end
    end
  end
end
