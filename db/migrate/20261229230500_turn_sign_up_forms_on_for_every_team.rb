# Every team has sign-up forms. `signup_forms_enabled` stays to turn them off
# for one.
class TurnSignUpFormsOnForEveryTeam < ActiveRecord::Migration[8.1]
  def up
    change_column_default :teams, :signup_forms_enabled, from: false, to: true
    execute "UPDATE teams SET signup_forms_enabled = #{connection.quoted_true}"
  end

  def down
    change_column_default :teams, :signup_forms_enabled, from: true, to: false
  end
end
