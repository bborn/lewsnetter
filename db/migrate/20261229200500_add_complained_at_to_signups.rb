# When somebody marked a sign-up form's confirmation email as spam.
class AddComplainedAtToSignups < ActiveRecord::Migration[8.1]
  def change
    add_column :signups, :complained_at, :datetime
  end
end
