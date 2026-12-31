# Buying extra AI (AI::Pack) for a team, on its "AI" page. Admins only.
class Account::AIPacksController < Account::ApplicationController
  before_action :load_team

  # Each one opens a page at Stripe. Per team.
  rate_limit to: 10, within: 1.hour, by: -> { "team-#{@team.id}" }, only: :create, with: -> {
    back alert: "That's 10 tries in an hour. Try again later."
  }

  # POST /account/teams/:team_id/ai_packs
  def create
    return back(alert: "Confirm your email address first. The link is in the email we sent you.") unless current_user.email_verified?

    pay_at = AI::Purchase.checkout(@team, email: current_user.email, back_to: account_team_ai_url(@team),
      return_to: ->(purchase) { account_team_ai_pack_url(@team, purchase.id) })
    return back(notice: "Your last payment came through and its AI was added. You weren't charged again.") if pay_at.nil?

    redirect_to pay_at, allow_other_host: true
  rescue AI::Purchase::Refused => error
    back alert: error.message
  rescue ::Stripe::StripeError => error
    report(error)
    back alert: "The payment page couldn't be opened. Nothing was charged. Try again in a minute."
  end

  # GET /account/teams/:team_id/ai_packs/:id, where Stripe sends people after they paid.
  def show
    purchase = @team.ai_purchases.find_by(id: params[:id])
    return back if purchase.nil?

    # Its event may have been first.
    return back(notice: "Payment received. The AI was added.") if purchase.paid_at || purchase.sync == :paid

    back notice: "Your payment is still being confirmed. The AI shows up here when it is."
  rescue ::Stripe::StripeError => error
    report(error)
    back notice: "Your payment is still being confirmed. The AI shows up here when it is."
  end

  private

  def load_team
    @team = current_user.teams.find(params[:team_id])
    raise ActionController::RoutingError, "Not Found" unless AI::Access.new(@team).own_key_page?
    authorize! :create, AI::Purchase.new(team: @team)
  end

  def back(**message) = redirect_to([:account, @team, :ai], **message)

  def report(error)
    Rails.logger.error("[ai] team #{@team.id} purchase: #{error.class}: #{error.message}")
    Sentry.capture_exception(error)
  end
end
