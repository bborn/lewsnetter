# Optional per-team send window: sequence steps only go out on allowed
# weekdays between start and end hour, in the recipient's time zone. Off by
# default, so every existing team behaves as before.
class AddSendWindowToTeams < ActiveRecord::Migration[8.1]
  def change
    add_column :teams, :send_window_enabled, :boolean, default: false, null: false
    add_column :teams, :send_window_days, :json, default: [1, 2, 3, 4, 5], null: false
    add_column :teams, :send_window_start_hour, :integer, default: 8, null: false
    add_column :teams, :send_window_end_hour, :integer, default: 18, null: false
    add_column :teams, :send_window_time_zone, :string
  end
end
