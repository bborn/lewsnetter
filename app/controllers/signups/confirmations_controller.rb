# Where the button in a confirmation email leads. The signed link is the
# credential, and it names one sign-up. GET only shows a page with a button,
# because mail scanners open every link: the button adds the person.
class Signups::ConfirmationsController < Signups::BaseController
  before_action :find_signup, except: :style
  before_action :already_decided, only: %i[show update]

  def show
  end

  def update
    return render(:refused, status: :gone) unless Signups::Confirmation.new(@signup, ip: client_ip).call
    go_to "/f/#{@form.slug}/welcome?go=#{Signups::PagesController.forward_token(@form)}"
  end

  # "I didn't ask for this", also in the email. Works as long as we have the
  # sign-up, even when the button to confirm no longer does.
  def stop
    render :stopped if Signups::Refusal.new(@signup).done?
  end

  def refuse
    Signups::Refusal.new(@signup).call
    render :stopped
  end

  # For the pages that belong to no form.
  def style
    response.set_header("Cache-Control", "public, max-age=300")
    render plain: look.css, content_type: "text/css"
  end

  private

  def find_signup
    @signup = Signup.find_by_token_for(:confirmation, params[:token].to_s)
    @form = @signup&.signup_form
    unless @form && here?(@form)
      @form = nil
      page_missing
    end
  end

  def already_decided
    if Signups::Confirmation.new(@signup, ip: nil).done?
      go_to "/f/#{@form.slug}/welcome"
    elsif @signup.blocked?
      render :refused, status: :gone
    elsif @signup.link_expired?
      render :expired, status: :gone
    end
  end
end
