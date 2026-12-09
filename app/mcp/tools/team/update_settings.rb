# frozen_string_literal: true

module Mcp
  module Tools
    module Team
      # Edits the calling team's sending settings. Today that's the marketing
      # send gap (see MarketingSendGap).
      class UpdateSettings < Mcp::Tool::Base
        tool_name "team_update_settings"
        requires_ability :manage, ::Team
        # Turning the gap on makes campaigns skip people and sequences wait.
        requires_approval
        description "Updates the calling team's sending settings. marketing_send_gap_hours: the " \
          "minimum hours between two marketing emails to one subscriber, campaigns and sequences " \
          "counted together. null or 0 turns it off. Inside the gap a campaign skips the " \
          "subscriber (recorded as a skipped delivery) and a sequence step waits until the gap " \
          "has passed. Sequences marked transactional (sequences_update) are exempt and don't count."
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["marketing_send_gap_hours"],
          properties: {
            marketing_send_gap_hours: {type: ["integer", "null"], minimum: 0, maximum: 24 * 365}
          }
        )

        def approval_summary(arguments:, context:)
          hours = arguments["marketing_send_gap_hours"].to_i
          if hours.positive?
            "Space marketing emails at least #{hours} #{"hour".pluralize(hours)} apart per subscriber"
          else
            "Turn off the gap between marketing emails"
          end
        end

        def call(arguments:, context:)
          team = context.team
          team.update!(marketing_send_gap_hours: arguments["marketing_send_gap_hours"])
          {marketing_send_gap_hours: team.marketing_send_gap_hours}
        rescue ActiveRecord::RecordInvalid => e
          raise Mcp::Tool::ArgumentError, e.record.errors.full_messages.to_sentence
        end
      end
    end
  end
end
