# frozen_string_literal: true

module Mcp
  module Tools
    module Campaigns
      class SendNow < Mcp::Tool::Base
        include Mcp::Tools::Serializers
        include Mcp::Tool::AudienceGuard
        include Mcp::Tool::SendGuard

        tool_name "campaigns_send_now"

        requires_ability :send_now, ::Campaign
        hidden_from_in_app_agent
        destructive
        description <<~DESC
          Enqueues the campaign for immediate delivery via SendCampaignJob. Only draft
          or scheduled campaigns are sendable — any other status returns an error.
          Returns the enqueued status and the expected status_after ("sending") plus the
          subscriber count that will receive the campaign. Refuses, with what to fix, when
          the campaign has no sender address, the email has no unsubscribe link or postal
          address, its template is still the untouched sample, or the team has no SES, and
          when it has more recipients than the AWS account may still send to today, unless
          spread_over_days is true.
          warnings names a problem with the campaign's template, such as a missing {{body}}.
        DESC
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["id"],
          properties: {
            id: {type: "integer"},
            all_subscribers: Mcp::Tool::AudienceGuard::ALL_SUBSCRIBERS_PROPERTY,
            spread_over_days: Mcp::Tool::SendGuard::SPREAD_PROPERTY
          }
        )

        def call(arguments:, context:)
          campaign = context.team.campaigns.find_by!(id: arguments["id"])

          unless campaign.sendable?
            return {
              enqueued: false,
              campaign_id: campaign.id,
              status_after: campaign.status,
              error: "Only draft or scheduled campaigns can be sent (current status: #{campaign.status})"
            }
          end

          require_audience!(campaign, arguments)
          if (problem = send_problem(campaign) || daily_limit_problem(campaign, arguments))
            return {enqueued: false, campaign_id: campaign.id, status_after: campaign.status, error: problem}
          end

          subscriber_count = campaign.recipient_count || 0
          unless campaign.send_now!(spread: arguments["spread_over_days"] == true)
            return {enqueued: false, campaign_id: campaign.id, status_after: campaign.status, error: "This campaign has already started."}
          end

          {
            enqueued: true,
            campaign_id: campaign.id,
            status_after: campaign.room_to_send? ? "sending" : "scheduled",
            waiting_for_other_campaigns: !campaign.room_to_send?,
            subscriber_count: subscriber_count,
            spread_over_days: campaign.spread_over_days?,
            warnings: template_warnings(campaign)
          }
        end
      end
    end
  end
end
