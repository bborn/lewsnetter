# Public unsubscribe endpoint. No login: the signed token IS the credential.
#
# GET only shows a page with a button, because spam filters open every link in
# an email. POST unsubscribes at once: from that button, and from mail apps'
# own unsubscribe button (RFC 8058 "List-Unsubscribe-Post").
class UnsubscribeController < ApplicationController
  # BulletTrain's base controller pulls in protect_from_forgery; the
  # one-click POST from email clients won't carry a CSRF token, so we skip
  # it for this public endpoint only.
  skip_before_action :verify_authenticity_token, raise: false
  skip_before_action :authenticate_user!, raise: false

  layout "unsubscribe"

  # Changes nothing, for HEAD too.
  def show
    return render_invalid unless find_rows

    if @rows.any? { |row| row[:subscribed] }
      @unsubscribe_team_name = @subscriber.team.name
    else
      render_done
    end
  end

  def update
    return render_invalid unless find_rows

    list = "newsletter"
    # Mailkick's has_subscriptions macro defines a positional-arg unsubscribe.
    # We guard with respond_to? so the controller still works if mailkick is
    # removed later.
    if @subscriber.respond_to?(:unsubscribe)
      @rows.each do |row|
        row.unsubscribe(list)
      rescue ArgumentError
        # Fall through; we still flip the legacy boolean below.
      end
    end

    unsubscribed_at = Time.current
    @subscriber.update_columns(
      subscribed: false,
      unsubscribed_at: unsubscribed_at
    )
    Subscriber.where(id: @rows).subscribed.update_all(
      subscribed: false,
      unsubscribed_at: unsubscribed_at
    )

    render_done
  end

  private

  # The row the link was made for, and every row of the team with its address.
  # One person can have several (an import by email and a sync by external_id),
  # and a campaign mails any of them whose `subscribed` column is still true.
  def find_rows
    @subscriber = find_subscriber
    @rows = [@subscriber] | @subscriber.team.subscribers.with_email(@subscriber.email).to_a if @subscriber
  end

  def render_done
    @team = @subscriber.team
    @unsubscribe_team_name = @team&.name
    @contact_email = contact_email_for(@subscriber)
    @status = :ok
    render :update
  end

  # We deliberately do NOT 404 here: a real subscriber clicking a stale or
  # malformed link must not be left thinking we lost track of them. Render
  # the friendly "this link is invalid or expired" page (still 200) with a
  # mailto fallback so they can get a human to remove them. We can't tell
  # which team sent the mail, so the fallback is the instance's abuse
  # address (if the operator set one).
  def render_invalid
    @status = :invalid
    @unsubscribe_team_name = nil
    @contact_email = ENV["LEWSNETTER_ABUSE_EMAIL"].presence
    render :update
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
    # Tokens MUST be signed global IDs. We previously fell back to
    # `Subscriber.find_by(id: token)` for "legacy / manual links" — that path
    # let any unauthenticated attacker iterate /unsubscribe/1, /unsubscribe/2,
    # etc., and mass-unsubscribe every team's subscribers. The signed token is
    # now the only acceptable credential. See docs/security/2026-05-19-data-isolation-audit.md (C1).
    UnsubscribeUrlHelper.find_subscriber(params[:token])
  end
end
