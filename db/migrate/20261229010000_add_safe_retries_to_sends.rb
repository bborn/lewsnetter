# deliveries.failure_kind: why a delivery failed ("refused", "not_rendered" or
# "unknown", see Delivery). Nil on rows from before this.
# campaigns.resume_at: when a send that Amazon SES turned away for now carries
# on by itself.
class AddSafeRetriesToSends < ActiveRecord::Migration[8.1]
  def change
    add_column :deliveries, :failure_kind, :string
    add_column :campaigns, :resume_at, :datetime
  end
end
