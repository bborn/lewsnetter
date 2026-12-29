class AddConnectionIdToOauthAccessTokens < ActiveRecord::Migration[8.1]
  def change
    add_column :oauth_access_tokens, :connection_id, :string
    add_index :oauth_access_tokens, :connection_id
  end
end
