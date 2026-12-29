class AddPublicNameAndRequiredFirstNameToSignupForms < ActiveRecord::Migration[8.1]
  def change
    # What people sign up for, in the owner's words: "the Sunday notes".
    add_column :signup_forms, :public_name, :string
    add_column :signup_forms, :first_name_required, :boolean, default: false, null: false
  end
end
