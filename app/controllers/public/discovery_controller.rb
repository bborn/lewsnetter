# robots.txt, sitemap.xml and llms.txt. Served by Rails so the links follow the
# deployment's own hostname (MARKETING_BASE_URL, else the request host).
class Public::DiscoveryController < ActionController::Base
  include MarketingHost

  helper MarketingHelper

  # Paths of every public page worth indexing.
  PAGES = %w[/ /pricing /facts /privacy /terms /dpa /acceptable-use].freeze

  # Only on installs that publish the marketing content.
  GUIDE_PAGES = %w[/guides /guides/send-newsletter-from-claude /data/newsletter-sending-cost].freeze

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
    pages = marketing_base ? PAGES + GUIDE_PAGES : PAGES
    @urls = pages.map { |path| "#{base_url}#{path}" }
    render formats: :xml
  end

  def llms
    render formats: :text, content_type: "text/plain"
  end

  private

  def base_url
    marketing_base || AllowedHosts.origin || request.base_url
  end
  helper_method :base_url
end
