# A team's own key for the AI (AI::Key). One for each team, gone with the team.
class CreateAIKeys < ActiveRecord::Migration[8.1]
  def change
    create_table :ai_keys do |t|
      t.references :team, null: false, foreign_key: {on_delete: :cascade}, index: {unique: true}
      t.text :api_key, null: false
      t.datetime :saved_at, null: false
      t.string :problem
      t.datetime :problem_at
      t.timestamps
    end
  end
end
