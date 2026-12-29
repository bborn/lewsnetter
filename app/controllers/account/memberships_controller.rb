class Account::MembershipsController < Account::ApplicationController
  include Account::Memberships::ControllerBase

  rescue_from Memberships::KeepsBillingAdmin::Refused do |refused|
    respond_to do |format|
      format.html { redirect_to account_team_memberships_path(@team), alert: refused.message }
      format.json { render json: {base: [refused.message]}, status: :unprocessable_entity }
    end
  end

  private

  def permitted_fields
    [
      # 🚅 super scaffolding will insert new fields above this line.
    ]
  end

  def permitted_arrays
    {
      # 🚅 super scaffolding will insert new arrays above this line.
    }
  end

  def process_params(strong_params)
    # 🚅 super scaffolding will insert processing for new fields above this line.
    strong_params
  end
end
