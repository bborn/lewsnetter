# URL helpers for cross-host links on the marketing surface
# (e.g. lewsnetter.dev → app.lewsnetter.dev for the hosted version).
# Self-hosters who run a single-host deployment don't set APP_BASE_URL
# and these fall back to same-host route helpers.
module MarketingHelper
  # `APP_BASE_URL` is the canonical app host. Hosted Lewsnetter sets this
  # to "https://app.lewsnetter.dev"; self-hosters typically leave it
  # unset so all routes resolve same-host.
  def app_base_url
    ENV["APP_BASE_URL"].presence
  end

  # With ALLOWED_HOSTS set, BASE_URL stands in for the request's host.
  def app_address
    app_base_url || AllowedHosts.origin
  end

  def app_sign_in_url
    app_address ? "#{app_address}/users/sign_in" : new_user_session_url
  end

  def app_sign_up_url
    app_address ? "#{app_address}/users/sign_up" : new_user_registration_url
  end

  def source_repo_url
    Brand.source_repo_url
  end

  # Monthly hosted price in dollars, from the billing config.
  def hosted_monthly_price
    Billing::HostedPrice.dollars
  end

  # Amazon's own list prices per 1,000 emails, from
  # https://aws.amazon.com/ses/pricing/. Update the date with the numbers.
  SES_RATES = {essentials: 0.16, a_la_carte: 0.10}.freeze

  def ses_rate(plan)
    SES_RATES.fetch(plan)
  end

  def ses_prices_checked_on
    "December 28, 2026"
  end

  def mcp_tool_count
    Mcp::Tool::Loader.load_all.size
  end

  # Guides and price data are our own marketing content, so installs without a
  # marketing site don't publish or link them.
  def guides_published?
    ENV["MARKETING_BASE_URL"].present?
  end

  # Whole dollars without cents, otherwise two decimals: $46, $13.50.
  def short_price(amount)
    (amount % 1).zero? ? "$#{number_with_delimiter(amount.to_i)}" : "$#{format("%.2f", amount)}"
  end

  # The one URL search engines should index for a public page, so copies on
  # app. or branded hosts don't compete with it.
  def canonical_url(path)
    base = ENV["MARKETING_BASE_URL"].presence&.chomp("/") || AllowedHosts.origin || request.base_url
    "#{base}#{path}"
  end

  def app_dashboard_url
    app_address ? "#{app_address}/account" : account_dashboard_url
  end
end
