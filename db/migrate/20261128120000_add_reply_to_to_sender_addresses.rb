class AddReplyToToSenderAddresses < ActiveRecord::Migration[8.1]
  def change
    add_column :sender_addresses, :reply_to, :string
  end
end
