# ses_paces: how fast each AWS account may send, shared by every team, campaign
# and sequence that sends through it. See Ses::Pace.
class CreateSesPaces < ActiveRecord::Migration[8.1]
  def change
    create_table :ses_paces do |t|
      t.string :account_key, null: false, index: {unique: true}
      t.float :max_per_second
      # Seconds since 1970, because the next slot is worked out with fractions.
      t.float :next_slot_at, null: false, default: 0
      t.float :slowed_to
      t.float :slowed_at
      t.integer :unanswered_in_a_row, null: false, default: 0
      t.datetime :held_until
      t.string :hold_reason
      t.datetime :checked_at
      t.timestamps
    end
    add_column :team_ses_configurations, :aws_account_id, :string
  end
end
