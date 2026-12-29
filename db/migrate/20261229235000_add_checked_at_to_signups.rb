# For forms without a confirmation email. `checked_at`: the check for bots was
# passed, so the address may be added at once. `domain_digest`: counts how many
# addresses of one domain are added that way, without the address being readable.
class AddCheckedAtToSignups < ActiveRecord::Migration[8.1]
  def change
    add_column :signups, :checked_at, :datetime
    add_column :signups, :domain_digest, :string
    add_index :signups, [:domain_digest, :created_at], where: "checked_at IS NOT NULL"
  end
end
