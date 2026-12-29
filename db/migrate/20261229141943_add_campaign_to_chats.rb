# The email a chat with the agent is about, when it was started in the email
# editor. No foreign key: SQLite would have to rebuild the table to add one.
class AddCampaignToChats < ActiveRecord::Migration[8.1]
  def change
    add_reference :chats, :campaign, null: true, foreign_key: false
  end
end
