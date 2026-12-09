# Which campaign holds a subscriber's marketing send gap claim, if any.
# A campaign send stamps last_marketing_sent_at for a whole batch before it
# mails anyone; if the worker is killed mid-batch, a resume uses this to
# recognise its own unreleased claims instead of skipping those people.
# Sequence claims leave it NULL.
class AddLastMarketingCampaignIdToSubscribers < ActiveRecord::Migration[8.1]
  def change
    add_column :subscribers, :last_marketing_campaign_id, :bigint
  end
end
