# robots.txt, sitemap.xml and llms.txt. Served by Rails so the links follow the
# deployment's own hostname (MARKETING_BASE_URL, else the request host).
class Public::DiscoveryController < ActionController::Base
  include MarketingHost

  helper MarketingHelper

  # Paths of every public page worth indexing.
  PAGES = %w[/ /pricing /facts /privacy /terms /dpa /acceptable-use].freeze

  before_action { expires_in 1.hour, public: true }

  def robots
    render plain: <<~ROBOTS
      User-agent: *
      Disallow: /account/
      Disallow: /unsubscribe/
      Disallow: /track/

      Sitemap: #{base_url}/sitemap.xml
    ROBOTS
  end

  def sitemap
    @urls = PAGES.map { |path| "#{base_url}#{path}" }
    render formats: :xml
  end

  def llms
    render formats: :text, content_type: "text/plain"
  end

  private

  def base_url
    marketing_base || request.base_url
  end
  helper_method :base_url
end
