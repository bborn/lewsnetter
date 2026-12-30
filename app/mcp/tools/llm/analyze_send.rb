# frozen_string_literal: true

module Mcp
  module Tools
    module Llm
      class AnalyzeSend < Mcp::Tool::Base
        tool_name "llm_analyze_send"
        read_only
        requires_ability :read, ::Campaign
        description "Generates a post-send analysis of a campaign in markdown: what worked, what didn't, and what to try next. Wraps AI::PostSendAnalyst."
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["campaign_id"],
          properties: {
            campaign_id: {type: "integer"}
          }
        )

        def call(arguments:, context:)
          campaign = context.team.campaigns.find_by!(id: arguments["campaign_id"])

          access = AI::Access.new(context.team)
          unless access.usable?
            return {configured: false, error: "LLM not configured. Set credentials.llm.api_key or ANTHROPIC_API_KEY."}
          end
          if (why = access.refusal)
            return {configured: true, error: why}
          end

          analyst = AI::PostSendAnalyst.new(campaign: campaign)
          markdown = analyst.call
          return {configured: true, error: analyst.problem} if analyst.problem
          {configured: true, markdown: markdown, campaign_id: campaign.id}
        end
      end
    end
  end
end
