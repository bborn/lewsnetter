class AddMadeFromToEmailImages < ActiveRecord::Migration[8.1]
  def change
    add_column :email_images, :made_from, :string
    add_index :email_images, [:team_id, :made_from], unique: true
  end
end
