# frozen_string_literal: true

module Mcp
  module Tools
    module Team
      class GetCurrent < Mcp::Tool::Base
        tool_name "team_get_current"
        read_only
        requires_ability :read, ::Team
        description "Returns the id, name, and slug of the team that owns the calling token " \
          "(slug is the team identifier the REST API accepts, the value for lewsnetter-rails team_slug), " \
          "plus marketing_send_gap_hours (minimum hours between marketing emails to one " \
          "subscriber; null means no gap), and the send window settings (send_window_enabled, " \
          "send_window_days, send_window_start_hour, send_window_end_hour, send_window_time_zone), " \
          "and physical_postal_address (the sender's address added to every marketing email; null means none saved)."
        arguments_schema(type: "object", properties: {}, additionalProperties: false)

        def call(arguments:, context:)
          team = context.team
          {id: team.id, name: team.name, slug: team.to_param}.merge(self.class.settings(team))
        end

        # The sending settings team_update_settings can change.
        def self.settings(team)
          {marketing_send_gap_hours: team.marketing_send_gap_hours,
           send_window_enabled: team.send_window_enabled,
           send_window_days: team.send_window_days,
           send_window_start_hour: team.send_window_start_hour,
           send_window_end_hour: team.send_window_end_hour,
           send_window_time_zone: team.send_window_time_zone,
           physical_postal_address: team.ses_configuration&.physical_postal_address.presence}
        end
      end
    end
  end
end
