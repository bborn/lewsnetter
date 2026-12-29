# What the public pages of a sign-up form share. Strangers open them, on a
# customer's host or on the app's own, so they never touch a session: no cookie
# is read or set, whoever is signed in beside them.
class Signups::BaseController < ActionController::Base
  include CloudflareClientIp

  # There is no session to protect. Forms on other sites post here too.
  skip_forgery_protection
  layout "signups"

  before_action :lock_down
  helper_method :look, :sender_line

  private

  # UseConfiguredAddress puts the same rules on every customer's host. These
  # pages need them on the app's host as well: what is on them is a customer's.
  def lock_down
    request.session_options[:skip] = true
    AllowedHosts::CUSTOMER_HOST_HEADERS.each { |name, value| response.set_header(name, value) }
    response.set_header("Cache-Control", "no-store")
  end

  # A customer's host has only the forms of the team that owns it. That is
  # stricter than for links in sent emails, which also open on a host that has
  # gone to another team since.
  def here?(form)
    return false unless form.team.signup_forms_enabled?

    request.get_header(AllowedHosts::LINK_HOST_TEAMS).nil? ||
      LinkHost.exists?(host: AllowedHosts.plain(request.host), team_id: form.team_id, duplicate: false)
  end

  # Only the path: a whole address with another scheme or port than the page's
  # would be blocked by the policy when it follows a form.
  def go_to(path) = head(:see_other, location: path)

  def page_missing = render("signups/missing", status: :not_found)

  def look = @form ? Signups::Look.for(@form.team) : Signups::Look.plain

  def sender_line
    [@form.team.name, PostalAddress.one_line(@form.team.ses_configuration&.physical_postal_address)].compact_blank.join(" · ") if @form
  end
end
