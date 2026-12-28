# Hosts that run the product on `app.` and the marketing site elsewhere set
# MARKETING_BASE_URL. Single-host installs don't, and everything stays put.
module MarketingHost
  extend ActiveSupport::Concern

  private

  def marketing_base
    ENV["MARKETING_BASE_URL"].presence&.chomp("/")
  end

  def on_app_subdomain?
    request.host.start_with?("app.")
  end

  def separate_marketing_host?
    host = URI.parse(marketing_base).host if marketing_base
    host.present? && !host.casecmp?(request.host)
  end

  def redirect_app_host_to_marketing
    return unless on_app_subdomain? && separate_marketing_host?

    redirect_to "#{marketing_base}#{request.fullpath}", status: :moved_permanently, allow_other_host: true
  end
end
