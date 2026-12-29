# The emailed link that verifies a user's address, and the button that
# sends a fresh one. The link only works while signed in as the account it
# was sent to, which proves both the password and the inbox. That also
# keeps mail scanners that prefetch links from verifying anything, and a
# link sent to an account someone else registered on your address can't be
# used by you to hand them operator access. Unverified users can still use
# the whole app; the flag only matters to operator checks
# (User#developer?, Team#billing_exempt?).
class EmailVerificationsController < ApplicationController
  RESEND_LIMIT = 3
  RESEND_WINDOW = 1.hour

  before_action :authenticate_user!

  # Per user. The store is Rails.cache, which in production is the on-disk
  # file store shared by all Puma workers.
  rate_limit to: RESEND_LIMIT, within: RESEND_WINDOW, by: -> { current_user.id }, only: :create, with: -> {
    redirect_to edit_account_user_path(current_user), alert: "You've asked for several links already. Please try again in an hour."
  }

  def show
    user = User.find_by_token_for(:email_verification, params[:token].to_s)

    if user.nil?
      redirect_to edit_account_user_path(current_user), alert: "That verification link has expired or was already used."
    elsif user != current_user
      redirect_to edit_account_user_path(current_user), alert: "That verification link is for a different account. Sign in as that account, then open the link again."
    elsif user.verify_email!
      redirect_to edit_account_user_path(current_user), notice: "Thanks, your email address is verified."
    else
      redirect_to edit_account_user_path(current_user), alert: "That verification link has expired or was already used."
    end
  end

  def create
    if current_user.email_verified?
      redirect_to edit_account_user_path(current_user), notice: "Your email address is already verified."
    else
      EmailVerificationMailer.verify(current_user).deliver_later
      redirect_to edit_account_user_path(current_user), notice: "We sent a new verification link to #{current_user.email}."
    end
  end
end
