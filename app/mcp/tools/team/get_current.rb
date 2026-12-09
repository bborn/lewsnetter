# frozen_string_literal: true

module Mcp
  module Tools
    module Team
      class GetCurrent < Mcp::Tool::Base
        tool_name "team_get_current"
        read_only
        requires_ability :read, ::Team
        description "Returns the id, name, and slug of the team that owns the calling token, " \
          "plus marketing_send_gap_hours (minimum hours between marketing emails to one " \
          "subscriber; null means no gap)."
        arguments_schema(type: "object", properties: {}, additionalProperties: false)

        def call(arguments:, context:)
          team = context.team
          {id: team.id, name: team.name, slug: team.slug,
           marketing_send_gap_hours: team.marketing_send_gap_hours}
        end
      end
    end
  end
end
