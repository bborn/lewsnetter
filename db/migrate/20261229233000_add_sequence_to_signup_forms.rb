class AddSequenceToSignupForms < ActiveRecord::Migration[8.1]
  def change
    add_reference :signup_forms, :sequence, foreign_key: {on_delete: :nullify}
  end
end
