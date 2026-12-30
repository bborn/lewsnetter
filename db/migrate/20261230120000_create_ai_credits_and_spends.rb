# What a team may use of the AI, for whoever runs the app with a limit
# (AI::Allowance). Amounts are millionths of a dollar, so they add up exactly.
#
# Rows outlive the team they were for. What a deleted team used was still paid
# for, and still counts towards the limit for all teams.
class CreateAICreditsAndSpends < ActiveRecord::Migration[8.1]
  def change
    add_column :teams, :ai_monthly_limit, :decimal, precision: 10, scale: 2

    create_table :ai_credits do |t|
      t.references :team, foreign_key: {on_delete: :nullify}
      t.bigint :amount_micros, null: false
      t.bigint :used_micros, null: false, default: 0
      t.bigint :refunded_micros, null: false, default: 0
      t.bigint :taken_back_micros, null: false, default: 0
      t.string :reference, null: false, index: {unique: true}
      t.timestamps
      t.check_constraint "amount_micros >= 0 AND used_micros >= 0 AND taken_back_micros >= 0 AND used_micros + taken_back_micros <= amount_micros"
    end

    create_table :ai_spends do |t|
      t.references :team, foreign_key: {on_delete: :nullify}, index: false
      t.bigint :usage_id, null: false, index: {unique: true}
      t.string :request
      t.date :month, null: false, index: true
      t.bigint :monthly_micros, null: false, default: 0
      t.bigint :bought_micros, null: false, default: 0
      t.bigint :over_micros, null: false, default: 0
      t.timestamps
      t.index [:team_id, :month]
      t.check_constraint "monthly_micros >= 0 AND bought_micros >= 0 AND over_micros >= 0"
    end
  end
end
