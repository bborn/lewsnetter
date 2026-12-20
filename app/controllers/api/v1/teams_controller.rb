class Api::V1::TeamsController < Api::V1::ApplicationController
  include Api::V1::Teams::ControllerBase

  private

  def permitted_fields
    [
      :marketing_send_gap_hours,
      :send_window_enabled,
      :send_window_start_hour,
      :send_window_end_hour,
      :send_window_time_zone,
      {send_window_days: []},
      # 🚅 super scaffolding will insert new fields above this line.
    ]
  end

  def permitted_arrays
    {
      # 🚅 super scaffolding will insert new arrays above this line.
    }
  end

  def process_params(strong_params)
    strong_params
  end
end
