# When a form's admins last heard that its email can't go out, and that many
# people didn't ask for it. They hear each at most once a day.
class AddToldAtToSignupForms < ActiveRecord::Migration[8.1]
  def change
    add_column :signup_forms, :not_sending_told_at, :datetime
    add_column :signup_forms, :refusals_told_at, :datetime
  end
end
