# frozen_string_literal: true

module Mcp
  module Tools
    module Emails
      class Preview < Mcp::Tool::Base
        include Mcp::Tool::BlockEmails

        tool_name "emails_preview"
        read_only
        requires_ability :read, ::Campaign
        description <<~DESC
          An email made of blocks as one reader gets it, with their details filled in: the
          subject and the words, or the whole HTML if you can open it and look. Without a
          subscriber_id it shows what someone with no details on file gets, which is where
          missing fallbacks show.
        DESC
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["id"],
          properties: {
            id: ID,
            subscriber_id: {type: "integer"},
            html: {type: "boolean", description: "true for the HTML as well. It is long."}
          }
        )

        def call(arguments:, context:)
          campaign = find_email(context, arguments["id"])
          reader = if arguments["subscriber_id"]
            context.team.subscribers.find_by!(id: arguments["subscriber_id"])
          else
            Subscriber.new(team: context.team, email: "someone@example.com", subscribed: true, custom_attributes: {})
          end
          result = by_the_rules { CampaignRenderer.new(campaign: campaign, subscriber: reader).call }

          {subject: result.subject, preheader: campaign.preheader.to_s, text: result.text, bytes: result.html.bytesize, html: (result.html if arguments["html"])}.compact
        rescue LimitedLiquid::TooMuchWork, CampaignRenderer::TooDeep, CampaignRenderer::TooLong => e
          raise Mcp::Tool::ArgumentError, e.message
        end
      end
    end
  end
end
