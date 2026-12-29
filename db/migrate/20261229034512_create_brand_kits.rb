# How a team's emails look: name, logo, colors, fonts and buttons. See
# app/models/brand_kit.rb.
class CreateBrandKits < ActiveRecord::Migration[8.1]
  def change
    create_table :brand_kits do |t|
      t.references :team, null: false, foreign_key: true, index: {unique: true}
      t.string :name
      t.string :logo_url
      t.string :logo_dark_url
      t.integer :logo_width
      t.string :logo_tone
      t.json :look, null: false, default: {}
      t.integer :lock_version, null: false, default: 0
      t.timestamps
    end
  end
end
