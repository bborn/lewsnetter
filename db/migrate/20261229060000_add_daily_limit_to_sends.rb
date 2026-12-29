# campaigns.spread_over_days: send what the AWS account may send in a day, and
# the next part a day later. quota_checked_at: when Amazon last told us how
# much this account has sent.
class AddDailyLimitToSends < ActiveRecord::Migration[8.1]
  def change
    add_column :campaigns, :spread_over_days, :boolean, default: false, null: false
    add_column :team_ses_configurations, :quota_checked_at, :datetime
  end
end
