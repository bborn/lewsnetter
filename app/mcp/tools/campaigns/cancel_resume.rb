# frozen_string_literal: true

module Mcp
  module Tools
    module Campaigns
      class CancelResume < Mcp::Tool::Base
        include Mcp::Tools::Serializers

        tool_name "campaigns_cancel_resume"
        requires_ability :cancel_resume, ::Campaign
        description <<~DESC
          Keeps a stopped send from carrying on by itself. For a campaign whose status is
          "failed" and that has a resume_at (see campaigns_get): clears resume_at, so nobody
          else is mailed until someone resumes the send. It can't stop a send that is
          running. Returns canceled: false when the send wasn't waiting to carry on.
        DESC
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["id"],
          properties: {
            id: {type: "integer"}
          }
        )

        def call(arguments:, context:)
          campaign = context.team.campaigns.find_by!(id: arguments["id"])
          canceled = campaign.cancel_resume! ? true : false
          {canceled: canceled, campaign: serialize_campaign(campaign.reload)}
        end
      end
    end
  end
end
