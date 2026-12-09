# Minimum time between two marketing emails to one subscriber, campaigns and
# sequences counted together. NULL means no gap, which is every existing team.
#
# subscribers.last_marketing_sent_at is the clock the gap is measured from.
# Backfilled from the newest sent Delivery, so a team that turns the gap on
# right after this ships is measured from real history, not from zero.
class AddMarketingSendGap < ActiveRecord::Migration[8.1]
  def up
    add_column :teams, :marketing_send_gap_hours, :integer
    add_column :sequences, :transactional, :boolean, default: false, null: false
    add_column :subscribers, :last_marketing_sent_at, :datetime

    execute <<~SQL
      UPDATE subscribers
      SET last_marketing_sent_at = latest.sent_at
      FROM (
        SELECT subscriber_id, MAX(sent_at) AS sent_at
        FROM deliveries
        WHERE sent_at IS NOT NULL AND ses_message_id IS NOT NULL
        GROUP BY subscriber_id
      ) AS latest
      WHERE latest.subscriber_id = subscribers.id
    SQL
  end

  def down
    remove_column :subscribers, :last_marketing_sent_at
    remove_column :sequences, :transactional
    remove_column :teams, :marketing_send_gap_hours
  end
end
