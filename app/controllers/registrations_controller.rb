# Bullet Train's own, except for destroy.
class RegistrationsController < Devise::RegistrationsController
  include Registrations::ControllerBase

  # Deletes first, and only then signs the person out: Devise's own `destroy`
  # does nothing to an account that's already gone. A refusal shows the team
  # list, where the team can be deleted.
  def destroy
    resource.destroy
    return super if resource.destroyed?

    respond_to do |format|
      format.html { redirect_to account_teams_path, alert: resource.errors.full_messages.to_sentence, status: :see_other }
      format.json { render json: resource.errors, status: :unprocessable_entity }
    end
  end
end
