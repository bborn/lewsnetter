# One look at a team's website, to suggest a brand kit. See
# app/models/brand_reading.rb.
class CreateBrandReadings < ActiveRecord::Migration[8.1]
  def change
    create_table :brand_readings do |t|
      t.references :team, null: false, foreign_key: true
      t.string :website, null: false
      t.string :status, null: false, default: "waiting"
      t.json :result
      t.timestamps
    end
  end
end
