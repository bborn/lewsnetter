class CreateSignupFormDays < ActiveRecord::Migration[8.1]
  def change
    create_table :signup_form_days do |t|
      t.references :signup_form, null: false, foreign_key: {on_delete: :cascade}, index: false
      t.date :day, null: false
      t.integer :views, null: false, default: 0
      t.index [:signup_form_id, :day], unique: true
    end
  end
end
