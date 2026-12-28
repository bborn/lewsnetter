class Public::HomeController < Public::ApplicationController
  include MarketingHost

  # Public landing page at `/`. Two surfaces:
  #
  #   - lewsnetter.dev/ — marketing landing (this view)
  #   - app.lewsnetter.dev/ — bounce signed-in users to the dashboard;
  #     bounce signed-out users to the marketing apex when configured.
  def index
    if user_signed_in?
      # Signed in? Send to dashboard on the app subdomain (or current host
      # in dev). Cross-host redirects need allow_other_host since Rails 7.
      redirect_to dashboard_url_for(request), allow_other_host: true
    elsif on_app_subdomain? && separate_marketing_host?
      # Anonymous visitor hit app.<domain>/ — bounce to the marketing apex
      # so the landing renders at its canonical host.
      redirect_to "#{marketing_base}#{request.fullpath}", status: :moved_permanently, allow_other_host: true
    else
      render :index
    end
  end

  # Allow your application to disable public sign-ups and be invitation only.
  include InviteOnlySupport

  # Make Bullet Train's documentation available at `/docs`.
  include DocumentationSupport

  private

  def dashboard_url_for(request)
    app_base = ENV["APP_BASE_URL"].presence
    if app_base && !on_app_subdomain?
      "#{app_base.chomp("/")}/account"
    else
      account_dashboard_url
    end
  end
end
