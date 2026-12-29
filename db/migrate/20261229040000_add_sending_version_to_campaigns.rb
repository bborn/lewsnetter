# campaigns.sending_version: which template, sender and segment a send started
# with. After a restart it only carries on by itself if they're still the same.
class AddSendingVersionToCampaigns < ActiveRecord::Migration[8.1]
  def change
    add_column :campaigns, :sending_version, :string
  end
end
