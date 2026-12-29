class AddOverdueSinceToBillingSubscriptions < ActiveRecord::Migration[8.1]
  def up
    add_column :billing_subscriptions, :overdue_since, :datetime
    # Nobody has been told yet, so their time starts now.
    execute "UPDATE billing_subscriptions SET overdue_since = CURRENT_TIMESTAMP WHERE status = 'overdue'"
  end

  def down
    remove_column :billing_subscriptions, :overdue_since
  end
end
