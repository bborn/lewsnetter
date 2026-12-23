# Public unsubscribe endpoint. Both GET (link click from email) and POST
# (RFC 8058 one-click "List-Unsubscribe-Post") hit the same #update action.
# No authentication — the signed token IS the credential.
class UnsubscribeController < ApplicationController
  # BulletTrain's base controller pulls in protect_from_forgery; the
  # one-click POST from email clients won't carry a CSRF token, so we skip
  # it for this public endpoint only.
  skip_before_action :verify_authenticity_token, raise: false
  skip_before_action :authenticate_user!, raise: false

  layout "unsubscribe"

  def update
    subscriber = find_subscriber

    if subscriber.nil?
      # We deliberately do NOT 404 here: a real subscriber clicking a stale or
      # malformed link must not be left thinking we lost track of them. Render
      # the friendly "this link is invalid or expired" page (still 200) with a
      # mailto fallback so they can get a human to remove them. We can't tell
      # which team sent the mail, so the fallback is the instance's abuse
      # address (if the operator set one).
      @status = :invalid
      @unsubscribe_team_name = nil
      @contact_email = ENV["LEWSNETTER_ABUSE_EMAIL"].presence
      render :update
      return
    end

    # A person can be several rows in the team sharing one address (an import
    # by email plus a sync by external_id). Unsubscribe all of them, as bounces
    # and complaints do, so the next campaign can't pick the other row.
    rows = subscriber.team.subscribers.with_email(subscriber.email)
      .or(Subscriber.where(id: subscriber.id))
    rows.each { |row| unsubscribe_row(row) }

    subscriber.reload

    @subscriber = subscriber
    @team = subscriber.team
    @unsubscribe_team_name = @team&.name
    @contact_email = contact_email_for(subscriber)
    @status = :ok
    render :update
  end

  private

  def unsubscribe_row(subscriber)
    # Mailkick's has_subscriptions macro defines a positional-arg unsubscribe.
    # We guard with respond_to? so the controller still works if mailkick is
    # removed later.
    if subscriber.respond_to?(:unsubscribe)
      begin
        subscriber.unsubscribe("newsletter")
      rescue ArgumentError
        # Fall through; we still flip the legacy boolean below.
      end
    end

    subscriber.update_columns(
      subscribed: false,
      unsubscribed_at: Time.current
    )
  end

  # Where a re-subscribe request should go: the sender the subscriber last
  # heard from (its Reply-To if set), else any of the team's senders,
  # verified first. Nil when the team has no sender addresses.
  def contact_email_for(subscriber)
    sender = SenderAddress.joins(campaigns: :deliveries)
      .where(team_id: subscriber.team_id, deliveries: {subscriber_id: subscriber.id})
      .order("deliveries.created_at DESC, deliveries.id DESC").first
    sender ||= subscriber.team.sender_addresses.order(verified: :desc, id: :asc).first
    sender&.reply_to.presence || sender&.email
  end

  def find_subscriber
    token = params[:token].to_s
    return nil if token.blank?

    # Tokens MUST be signed global IDs. We previously fell back to
    # `Subscriber.find_by(id: token)` for "legacy / manual links" — that path
    # let any unauthenticated attacker iterate /unsubscribe/1, /unsubscribe/2,
    # etc., and mass-unsubscribe every team's subscribers. The signed token is
    # now the only acceptable credential. See docs/security/2026-05-19-data-isolation-audit.md (C1).
    GlobalID::Locator.locate_signed(token, for: "unsubscribe")
  rescue
    nil
  end
end
