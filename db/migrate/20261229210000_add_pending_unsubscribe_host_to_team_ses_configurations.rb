# A link host that a team typed and hasn't shown to be theirs yet.
class AddPendingUnsubscribeHostToTeamSesConfigurations < ActiveRecord::Migration[8.1]
  def change
    add_column :team_ses_configurations, :pending_unsubscribe_host, :string
  end
end
