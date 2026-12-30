class CreateAIPurchases < ActiveRecord::Migration[8.1]
  def change
    # What a team paid for extra AI (AI::Purchase). The AI itself is in ai_credits.
    create_table :ai_purchases do |t|
      # Kept when the team is deleted: a refund or a late payment can still come.
      t.references :team, foreign_key: {on_delete: :nullify}, type: :integer
      t.integer :price_cents, null: false
      t.string :currency, null: false
      t.bigint :ai_micros, null: false
      t.string :checkout_session_id, index: {unique: true}
      t.string :payment_intent_id, index: {unique: true}
      t.datetime :paid_at
      t.integer :refunded_cents, null: false, default: 0
      t.boolean :disputed, null: false, default: false
      # When to ask Stripe about it again. Nil when there is nothing to ask.
      t.datetime :check_at, index: true
      t.timestamps
      t.index :team_id, unique: true, where: "paid_at IS NULL", name: "index_ai_purchases_one_unpaid_per_team"
    end
  end
end
