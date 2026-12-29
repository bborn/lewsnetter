# The check for bots on forms without a confirmation email, at /check/<token>.
# It is the only page for strangers that runs a script, and it is on the app's
# own address: AllowedHosts keeps it off customers' hosts, whose policy allows
# none. So nothing a customer wrote is on it, only the colors of their form.
#
# The token names one sign-up. The page says the same whatever the address is.
class Signups::ChecksController < Signups::BaseController
  TRIES = 30

  before_action :find_signup
  before_action :settled
  rate_limit to: TRIES, within: 10.minutes, by: -> { client_ip_bucket }, only: :update, with: -> { unsure }

  def show
    return @unsure = true unless Signups::BotCheck.on?

    @nonce = SecureRandom.base64(18)
    policy "script-src" => "'nonce-#{@nonce}'", "frame-src" => "https://challenges.cloudflare.com"
  end

  # Finishes by itself when Cloudflare is sure. If not, the visitor can ask for
  # the confirmation email, which is what every other form sends.
  def update
    if params[:email_me].present?
      start_job(@signup)
      return go_on("sent")
    end
    return unsure unless Signups::BotCheck.on? && Signups::BotCheck.new(@signup).passed?(params["cf-turnstile-response"], host: request.host)

    Signup.where(id: @signup.id, state: "received", checked_at: nil).update_all(checked_at: Time.current)
    start_job(@signup)
    go_on(form.adds_at_once? ? "welcome" : "sent")
  end

  private

  # Not @form: the layout puts the name and logo of that one on the page.
  def form = @signup.signup_form

  def find_signup
    @signup = Signup.find_by_token_for(:check, params[:token].to_s)
    return page_missing unless @signup && here?(form)

    @style = "/f/#{form.slug}/style.css"
    policy "form-action" => "'self' #{"https://#{form.host}" if elsewhere?}".strip
  end

  # A reload, or somebody who comes back. SignupUpkeepJob sends the confirmation
  # email to those who never finished.
  def settled
    return go_on("welcome") if @signup.checked_at
    return go_on("sent") if !@signup.received? || @signup.created_at < Signup::JOB_LOST_AFTER.ago
    # The form's own page says that it's closed.
    go_on unless form.open?
  end

  def unsure
    @unsure = true
    render :show, status: :unprocessable_content
  end

  # Back to the form's own host.
  def go_on(page = nil)
    path = ["/f", form.slug, page].compact.join("/")
    path += "?go=#{Signups::PagesController.forward_token(form)}&at_once=1" if page == "welcome"
    go_to(elsewhere? ? "https://#{form.host}#{path}" : path)
  end

  def elsewhere? = Signups::BotCheck.origin.present? && request.host != form.host

  # The rules of the other pages, with these changed. The button leads back to
  # the form's host, which a browser only follows when the page allows it.
  def policy(changes)
    rules = response.get_header("content-security-policy").split("; ").to_h { it.split(" ", 2) }
    response.set_header("content-security-policy", rules.merge(changes).map { it.join(" ") }.join("; "))
  end
end
