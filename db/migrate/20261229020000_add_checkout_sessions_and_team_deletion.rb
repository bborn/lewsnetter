class AddCheckoutSessionsAndTeamDeletion < ActiveRecord::Migration[8.1]
  def change
    # Every Stripe Checkout Session opened for the record.
    add_column :billing_stripe_subscriptions, :checkout_session_ids, :json, default: [], null: false

    # Set while DeleteTeamJob works, and what went wrong if it failed.
    add_column :teams, :deletion_requested_at, :datetime
    add_column :teams, :deletion_error, :string
  end
end
