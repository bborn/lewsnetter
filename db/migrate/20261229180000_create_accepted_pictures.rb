# Picture addresses a person said yes to. See app/models/accepted_picture.rb.
class CreateAcceptedPictures < ActiveRecord::Migration[8.1]
  def change
    create_table :accepted_pictures do |t|
      t.references :team, null: false, foreign_key: true, index: false
      # Set when it counts for one email only.
      t.references :campaign, foreign_key: {on_delete: :cascade}
      t.references :user, foreign_key: {on_delete: :nullify}
      t.text :address, null: false
      t.string :digest, null: false
      t.timestamps
    end
    add_index :accepted_pictures, [:team_id, :digest]
  end
end
