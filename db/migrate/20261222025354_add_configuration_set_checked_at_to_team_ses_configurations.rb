# When we last looked up the team's SES configuration set, so a bulk send asks
# SES once and not for every batch. NULL means the next send looks it up, which
# is every existing team: some of them have no set yet.
class AddConfigurationSetCheckedAtToTeamSesConfigurations < ActiveRecord::Migration[8.1]
  def change
    add_column :team_ses_configurations, :configuration_set_checked_at, :datetime
  end
end
