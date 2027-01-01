# frozen_string_literal: true

module Mcp
  module Tools
    module Team
      class CustomAttributeSchema < Mcp::Tool::Base
        tool_name "team_custom_attribute_schema"
        read_only
        requires_ability :read, ::Team
        description "Lists the custom_attributes of the team's subscribers with their types. The questions of its sign-up forms come first, also when nobody has answered yet. Useful for understanding what fields are available for segmentation and personalization."
        arguments_schema(
          type: "object",
          additionalProperties: false,
          properties: {
            limit: {type: "integer", minimum: 1, maximum: 500, default: 50, description: "How many people to look at for the types. It doesn't shorten the list."}
          }
        )

        def call(arguments:, context:)
          limit = arguments["limit"] || 50
          result = ::Team::CustomAttributeSchema.new(team: context.team, limit: limit).call
          {custom_attributes: result[:sample], sample_size: result[:sample_size]}
        end
      end
    end
  end
end
