# An email made of blocks: {"v": 1, "theme": {...}, "blocks": [...]}. When it's
# there it is the whole email, and body_markdown and body_mjml aren't used.
# See app/javascript/email_blocks.
class AddBodyBlocksToCampaigns < ActiveRecord::Migration[8.1]
  def change
    add_column :campaigns, :body_blocks, :json
  end
end
