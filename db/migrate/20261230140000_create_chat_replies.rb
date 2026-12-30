# The agent's replies that wait or run (ChatReply). A row goes when its reply
# ends, and with its chat, person or team.
class CreateChatReplies < ActiveRecord::Migration[8.1]
  def change
    create_table :chat_replies do |t|
      t.references :chat, null: false, foreign_key: {on_delete: :cascade}, index: {unique: true}
      t.references :user, null: false, foreign_key: {on_delete: :cascade}
      t.references :team, null: false, foreign_key: {on_delete: :cascade}
      t.references :message, foreign_key: {on_delete: :cascade}
      t.string :run_token
      t.integer :runs, null: false, default: 0
      t.boolean :stopped, null: false, default: false
      t.datetime :started_at
      t.datetime :claimed_at
      t.timestamps
    end
  end
end
