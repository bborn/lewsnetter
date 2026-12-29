# deliveries.failure_kind: why a delivery failed ("refused", "not_rendered" or
# "unknown", see Delivery). Nil on rows from before this.
# campaigns.resume_at: when a send that Amazon SES turned away for now carries
# on by itself.
class AddSafeRetriesToSends < ActiveRecord::Migration[8.1]
  def up
    add_column :deliveries, :failure_kind, :string
    add_column :campaigns, :resume_at, :datetime
    add_column :campaigns, :sending_job_id, :string
    # Failures where SES never answered. Anyone waiting on a retry in a
    # sequence right now may have that email, so they must not get it again.
    execute <<~SQL
      UPDATE deliveries SET failure_kind = 'unknown' WHERE status = 'failed' AND (
        error_message LIKE '%ReadTimeout%' OR error_message LIKE '%Connection reset%' OR error_message LIKE '%end of file%'
        OR error_message LIKE '%SSL_read%')
    SQL
  end

  def down
    remove_column :deliveries, :failure_kind
    remove_column :campaigns, :resume_at
    remove_column :campaigns, :sending_job_id
  end
end
