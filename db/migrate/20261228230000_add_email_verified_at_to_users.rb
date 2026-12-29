# Marks when a user proved they can read mail at their address. The
# operator checks (User#developer?, Team#billing_exempt?) count a match on
# DEVELOPER_EMAILS or BILLING_EXEMPT_EMAILS only once the address is
# verified. Everyone who already has an account is marked verified here,
# so only accounts registered from now on need the emailed link.
class AddEmailVerifiedAtToUsers < ActiveRecord::Migration[8.1]
  def up
    add_column :users, :email_verified_at, :datetime
    execute "UPDATE users SET email_verified_at = CURRENT_TIMESTAMP"
  end

  def down
    remove_column :users, :email_verified_at
  end
end
