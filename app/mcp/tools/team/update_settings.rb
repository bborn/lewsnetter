# frozen_string_literal: true

module Mcp
  module Tools
    module Team
      # Edits the calling team's sending settings: the marketing send gap
      # (see MarketingSendGap), the send window (see SendWindow) and the postal
      # address in marketing emails (see PostalAddress).
      class UpdateSettings < Mcp::Tool::Base
        SETTINGS = %w[
          marketing_send_gap_hours send_window_enabled send_window_days
          send_window_start_hour send_window_end_hour send_window_time_zone
        ].freeze

        tool_name "team_update_settings"
        requires_ability :manage, ::Team
        # Turning the gap or window on makes campaigns skip people and sequences wait.
        requires_approval
        description "Updates the calling team's sending settings. Send only the ones to change. " \
          "marketing_send_gap_hours: the minimum hours between two marketing emails to one " \
          "subscriber, campaigns and sequences counted together; null or 0 turns it off. Inside " \
          "the gap a campaign skips the subscriber (recorded as a skipped delivery) and a " \
          "sequence step waits until the gap has passed. Sequences marked transactional " \
          "(sequences_update) are exempt and don't count. " \
          "Send window: send_window_enabled turns on holding sequence steps outside allowed " \
          "times; send_window_days are the allowed weekdays (0 = Sunday .. 6 = Saturday, default " \
          "Monday to Friday); send_window_start_hour (0-23, default 8) up to send_window_end_hour " \
          "(1-24, default 18, exclusive) in the recipient's time zone; send_window_time_zone is " \
          "the IANA zone used when a subscriber has no valid \"timezone\" or \"time_zone\" custom " \
          "attribute (null falls back to the team's time zone, then UTC). A step due outside the " \
          "window waits for the next allowed slot. Transactional sequences are exempt. " \
          "physical_postal_address: the sender's real postal address (street, PO box or registered " \
          "private mailbox), added to every marketing email that doesn't already show it. Get it " \
          "from the user, never make one up. null clears it."
        arguments_schema(
          type: "object",
          additionalProperties: false,
          minProperties: 1,
          properties: {
            marketing_send_gap_hours: {type: ["integer", "null"], minimum: 0, maximum: 24 * 365},
            send_window_enabled: {type: "boolean"},
            send_window_days: {type: "array", items: {type: "integer", minimum: 0, maximum: 6}, uniqueItems: true},
            send_window_start_hour: {type: "integer", minimum: 0, maximum: 23},
            send_window_end_hour: {type: "integer", minimum: 1, maximum: 24},
            send_window_time_zone: {type: ["string", "null"]},
            physical_postal_address: {type: ["string", "null"], maxLength: 500}
          }
        )

        def approval_summary(arguments:, context:)
          parts = []
          if arguments.key?("marketing_send_gap_hours")
            hours = arguments["marketing_send_gap_hours"].to_i
            parts << if hours.positive?
              "Space marketing emails at least #{hours} #{"hour".pluralize(hours)} apart per subscriber"
            else
              "Turn off the gap between marketing emails"
            end
          end
          if arguments.key?("send_window_enabled")
            parts << (arguments["send_window_enabled"] ? "Turn on the send window" : "Turn off the send window")
          end
          if (arguments.keys & %w[send_window_days send_window_start_hour send_window_end_hour send_window_time_zone]).any?
            parts << "Change the send window times"
          end
          if arguments.key?("physical_postal_address")
            address = PostalAddress.one_line(arguments["physical_postal_address"])
            parts << (address ? "Set the postal address in marketing emails to \"#{address}\"" : "Remove the saved postal address")
          end
          parts.to_sentence
        end

        def call(arguments:, context:)
          team = context.team
          team.transaction do
            team.update!(arguments.slice(*SETTINGS))
            if arguments.key?("physical_postal_address")
              config = team.ses_configuration || team.build_ses_configuration
              config.update!(physical_postal_address: arguments["physical_postal_address"].presence)
            end
          end
          Team::GetCurrent.settings(team)
        rescue ActiveRecord::RecordInvalid => e
          raise Mcp::Tool::ArgumentError, e.record.errors.full_messages.to_sentence
        end
      end
    end
  end
end
