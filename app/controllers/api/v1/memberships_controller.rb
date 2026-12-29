class Api::V1::MembershipsController < Api::V1::ApplicationController
  include Api::V1::Memberships::ControllerBase

  # Bullet Train's, plus the reason when it's refused.
  def destroy
    render json: @membership.errors, status: :unprocessable_entity unless @membership.destroy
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
    strong_params
  end
end
