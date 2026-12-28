# frozen_string_literal: true

module Mcp
  module Tools
    module Campaigns
      class Schedule < Mcp::Tool::Base
        include Mcp::Tools::Serializers
        include Mcp::Tool::AudienceGuard

        tool_name "campaigns_schedule"

        requires_ability :send_now, ::Campaign
        hidden_from_in_app_agent
        destructive
        description <<~DESC
          Schedules a campaign for future delivery by setting status to "scheduled" and
          recording the scheduled_for datetime. The scheduled_for argument must be an
          ISO8601 datetime string. Raises ArgumentError if the string cannot be parsed, or
          if the email has no unsubscribe link or postal address or the team has no SES.
        DESC
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["id", "scheduled_for"],
          properties: {
            id: {type: "integer"},
            scheduled_for: {type: "string", description: "ISO8601 datetime string"},
            all_subscribers: Mcp::Tool::AudienceGuard::ALL_SUBSCRIBERS_PROPERTY
          }
        )

        def call(arguments:, context:)
          campaign = context.team.campaigns.find_by!(id: arguments["id"])
          require_audience!(campaign, arguments)

          parsed_time = begin
            Time.parse(arguments["scheduled_for"])
          rescue ArgumentError, TypeError
            raise Mcp::Tool::ArgumentError, "scheduled_for must be ISO8601"
          end

          problem = CampaignSendCheck.new(campaign).problem
          raise Mcp::Tool::ArgumentError, "Not scheduled. #{problem}" if problem

          # Recorded so the dispatcher knows a segment-less schedule was
          # confirmed for everyone (see ScheduledCampaignDispatchJob).
          campaign.update!(
            status: "scheduled",
            scheduled_for: parsed_time,
            all_subscribers_confirmed: arguments["all_subscribers"] == true
          )

          {
            scheduled: true,
            scheduled_for: parsed_time.iso8601,
            campaign: serialize_campaign(campaign)
          }
        end
      end
    end
  end
end
