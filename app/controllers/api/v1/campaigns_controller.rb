# Api::V1::ApplicationController is in the starter repository and isn't
# needed for this package's unit tests, but our CI tests will try to load this
# class because eager loading is set to `true` when CI=true.
# We wrap this class in an `if` statement to circumvent this issue.
if defined?(Api::V1::ApplicationController)
  class Api::V1::CampaignsController < Api::V1::ApplicationController
    account_load_and_authorize_resource :campaign, through: :team, through_association: :campaigns

    # GET /api/v1/teams/:team_id/campaigns
    def index
    end

    # GET /api/v1/campaigns/:id
    def show
    end

    # POST /api/v1/teams/:team_id/campaigns
    def create
      if @campaign.save
        render :show, status: :created, location: [:api, :v1, @campaign]
      else
        render json: @campaign.errors, status: :unprocessable_entity
      end
    end

    # PATCH/PUT /api/v1/campaigns/:id
    def update
      if @campaign.update(campaign_params)
        render :show
      else
        render json: @campaign.errors, status: :unprocessable_entity
      end
    end

    # DELETE /api/v1/campaigns/:id
    def destroy
      if @campaign.destroy
        head :no_content
      else
        render json: @campaign.errors, status: :unprocessable_entity
      end
    end

    private

    def apply_filters
      self.collection = collection.visible
    end

    module StrongParameters
      # Only allow a list of trusted parameters through.
      def campaign_params
        strong_params = params.require(:campaign).permit(
          *permitted_fields,
          :subject,
          :preheader,
          :body_markdown,
          :body_mjml,
          :plain_text_only,
          :delivery_format,
          :status,
          :scheduled_for,
          :email_template_id,
          :segment_id,
          :sender_address_id,
          # 🚅 super scaffolding will insert new fields above this line.
          *permitted_arrays,
          # Image uploads (logos, hero images). See EmailTemplate strong
          # params for rationale.
          assets: []
          # 🚅 super scaffolding will insert new arrays above this line.
        )

        # OpenAPI's parameter reporter only collects the permit filters.
        return strong_params unless params.respond_to?(:[])

        # The only status a client may set directly is "draft" (to redraft a
        # failed campaign). Scheduling goes through campaigns_schedule, which
        # enforces the all-subscribers confirmation, and sending through
        # send_now; any other status in the payload is dropped.
        strong_params.delete(:status) unless strong_params[:status].nil? || strong_params[:status] == "draft"

        process_params(strong_params)

        strong_params
      end
    end

    include StrongParameters
  end
else
  class Api::V1::CampaignsController
  end
end
