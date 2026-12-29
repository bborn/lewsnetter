# Link hosts a team used before. Pictures and links in emails already written
# still point at them.
class AddFormerUnsubscribeHostsToTeamSesConfigurations < ActiveRecord::Migration[8.1]
  def change
    add_column :team_ses_configurations, :former_unsubscribe_hosts, :json, default: [], null: false
  end
end
