# How-to guides and price data for the marketing site. Self-hosted installs
# (no MARKETING_BASE_URL) don't publish them.
class Public::GuidesController < Public::ApplicationController
  include MarketingHost

  before_action :require_marketing_site
  before_action :redirect_app_host_to_marketing

  def index
  end

  def send_from_claude
  end

  def sending_cost
    @costs = NewsletterCostComparison.new(
      hosted_price: helpers.hosted_monthly_price, ses_rate: helpers.ses_rate(:a_la_carte),
      app_name: t("application.name")
    )
  end

  private

  def require_marketing_site
    raise ActionController::RoutingError, "Not Found" unless helpers.guides_published?
  end
end
