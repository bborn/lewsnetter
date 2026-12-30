# Public SNS webhook for SES bounce + complaint notifications.
#
# Each tenant points their SNS topic at this URL. The webhook routes the
# notification back to the correct team by looking up
# Team::SesConfiguration via the topic ARN — so tenants are isolated and
# one team's bounces never affect another's subscribers.
#
# Mounted outside the Account:: namespace so it's reachable without auth.
# Authenticity is established TWO ways now (both required):
#
#   1. Cryptographic SNS signature verification via
#      Aws::SNS::MessageVerifier — proves the payload was signed by AWS
#      using a cert from sns.<region>.amazonaws.com. Closes H2/H3 in the
#      data-isolation audit.
#   2. TopicArn → Team::SesConfiguration lookup — routes the (now-trusted)
#      payload to the correct tenant. When several teams have the same
#      topic, the team whose Delivery has the event's message id gets it.
#
# In addition to flipping subscriber flags (used by segment filters), we
# update the matching `Delivery` row by `ses_message_id` so per-campaign
# postmortems show real bounce/complaint/delivered counts. The Delivery
# lookup is SCOPED to the team that owns the SNS topic so a stray event
# carrying another team's message id cannot pollute their stats.
class Webhooks::Ses::SnsController < ApplicationController
  skip_before_action :verify_authenticity_token
  skip_before_action :authenticate_user!, raise: false

  def create
    # Read once, verify, then parse. SNS POSTs `application/json` with the
    # signature baked into the body itself — there is no header to check.
    raw_body = request.body.read

    unless sns_signature_authentic?(raw_body)
      Rails.logger.warn("[SNS] signature verification failed; rejecting payload")
      head :bad_request
      return
    end

    payload =
      begin
        JSON.parse(raw_body)
      rescue JSON::ParserError
        head :bad_request and return
      end

    case payload["Type"]
    when "SubscriptionConfirmation"
      handle_subscription_confirmation(payload)
      head :ok
    when "Notification"
      handle_notification(payload)
      head :ok
    when "UnsubscribeConfirmation"
      # SNS sends one when a subscription is removed. Nothing to do.
      head :ok
    else
      head :bad_request
    end
  end

  # Hook so the test suite (and ad-hoc operator probes) can bypass real AWS
  # signature verification — production always runs the real verifier. We
  # expose it as a class-level toggle rather than env so the test suite can
  # opt-in per-test without polluting other suites.
  class << self
    # When true, the controller skips Aws::SNS::MessageVerifier. Default
    # false — verification is mandatory in every other env.
    attr_accessor :skip_signature_verification

    # Verifier instance is cached on the class so cert PEM downloads are
    # amortized across requests.
    def message_verifier
      @message_verifier ||= Aws::SNS::MessageVerifier.new
    end
  end

  private

  def handle_subscription_confirmation(payload)
    topic_arn = payload["TopicArn"]
    # A shared topic has one subscription to this URL, so confirming it once
    # is right whichever team we attribute it to in the log.
    configs = configs_for_topic(topic_arn)
    config = configs.first
    return unless config

    # Confirming requires a GET to the SubscribeURL. Net::HTTP is fine here.
    subscribe_url = payload["SubscribeURL"]
    return unless subscribe_url.present?

    require "net/http"
    begin
      Net::HTTP.get(URI(subscribe_url))
      Rails.logger.info("[SNS] confirmed subscription for team=#{config.team_id} topic=#{topic_arn}")
      # The topics are confirmed one by one, within seconds.
      configs.each { Ses::FeedbackForwarding.turn_off_later(it.team, wait: 1.minute) }
    rescue => e
      Rails.logger.warn("[SNS] failed to confirm subscription for team=#{config.team_id} topic=#{topic_arn}: #{e.class}: #{e.message}")
    end
  end

  def handle_notification(payload)
    topic_arn = payload["TopicArn"]
    configs = configs_for_topic(topic_arn)
    return if configs.empty?

    message =
      begin
        JSON.parse(payload["Message"].to_s)
      rescue JSON::ParserError
        Rails.logger.warn("[SNS] malformed Message JSON on topic=#{topic_arn}")
        return
      end

    mail = message["mail"] || {}
    message_id = mail["messageId"]
    team = team_for_message(configs, message_id, mail)
    if team.nil?
      Rails.logger.warn("[SNS] topic=#{topic_arn} is used by #{configs.size} teams and none of them sent message_id=#{message_id.inspect}; ignored")
      return
    end

    # SES publishes two different notification shapes to SNS:
    #   1. "SES Notifications" (legacy, set via VerifiedEmail/Identity): uses `notificationType`.
    #   2. "SES Event Publishing" (configuration set → SNS destination, what we use): uses `eventType`.
    # We accept either key so the handler works for both wirings.
    event_type = message["eventType"] || message["notificationType"]
    Rails.logger.info("[SNS] received event_type=#{event_type.inspect} team=#{team.id} topic=#{topic_arn} message_id=#{message_id.inspect} tag=#{tag_check(team, mail, message_id)}")

    if event_type == "Bounce" && Delivery.automatic_reply?(message.dig("bounce", "bounceType"), message.dig("bounce", "bounceSubType"))
      Rails.logger.info("[SNS] team=#{team.id} message_id=#{message_id.inspect} is an automatic reply, so the email arrived")
      event_type = "Delivery"
    end

    find_unconfirmed_delivery(team, mail, message_id, message, event_type)

    # Every handler below receives `team` so the Delivery lookup can be
    # scoped to the team that owns the SNS topic (H2 — prevents cross-
    # tenant pollution of stats).
    case event_type
    when "Bounce"
      handle_bounce(team, message["bounce"] || {}, message_id)
    when "Complaint"
      handle_complaint(team, message["complaint"] || {}, message_id)
    when "Reject"
      handle_reject(team, message["reject"] || {}, mail, message_id)
    when "Delivery"
      handle_delivery(team, message_id)
    when "Send"
      # Positive confirmation SES accepted the message for delivery. We
      # already wrote a `sent` Delivery row when calling SES; the row exists
      # before this event arrives. No-op aside from logging.
      Rails.logger.info("[SNS:send] team=#{team.id} message_id=#{message_id.inspect}")
    when "RenderingFailure", "Open", "Click"
      # RenderingFailure is a code bug to surface elsewhere. Open + Click
      # arrive only when SES-side tracking is enabled on the configuration
      # set; we use client-side tracking instead (Phase 2) so this is dead
      # code today — but we still log so we'd notice if it started firing.
      Rails.logger.info("[SNS:#{event_type.to_s.downcase}] team=#{team.id}")
    end
  end

  # Teams sharing an AWS account share its topics, and any team can enter
  # any ARN, so a topic alone doesn't say whose message an event is about.
  # When several teams claim it, the event goes to the team that sent the
  # message, found by its Delivery row; with none, it is ignored. A topic
  # with one team behaves as it always has.
  def team_for_message(configs, message_id, mail)
    return configs.first.team if configs.one?
    return nil if message_id.blank?

    teams = configs.map(&:team_id)
    Team.joins(campaigns: :deliveries).find_by(id: teams, deliveries: {ses_message_id: message_id}) ||
      Signup.find_by(team_id: teams, ses_message_id: message_id)&.team ||
      tagged_delivery(teams, mail)&.campaign&.team
  end

  # SES never answered for some emails, so their rows have no message id. The
  # event carries the row's id as a tag (see Delivery::SES_TAG). A row that is
  # still being handed to SES is left alone, and DeliveryEventJob comes back
  # to it. It does that for a busy database too.
  def find_unconfirmed_delivery(team, mail, message_id, message, event_type)
    return if message_id.blank? || !DeliveryEventJob::EVENTS.include?(event_type)
    return if delivery_for(team, message_id)
    return unless (delivery = tagged_delivery(team.id, mail))

    case confirm_sent(delivery, message_id)
    when :confirmed
      @deliveries[[team.id, message_id]] = delivery
      Rails.logger.info("[SNS] Delivery id=#{delivery.id} confirmed by #{event_type}")
    when :handing_over, :busy
      DeliveryEventJob.set(wait: DeliveryEventJob::WAIT).perform_later(delivery.id, message_id, event_type,
        at: Time.current,
        bounce_type: message.dig("bounce", "bounceType"), bounce_subtype: message.dig("bounce", "bounceSubType"),
        reason: message.dig("reject", "reason"))
    end
  rescue => e
    # As in update_delivery_for: the subscriber still has to be updated.
    Rails.logger.warn("[SNS] couldn't confirm a Delivery for message_id=#{message_id.inspect}: #{e.class}: #{e.message}")
  end

  def confirm_sent(delivery, message_id)
    delivery.confirm_sent!(message_id)
  rescue ActiveRecord::StatementTimeout, ActiveRecord::LockWaitTimeout
    :busy
  end

  def tag_on(mail)
    tags = mail["tags"] if mail.is_a?(Hash)
    Array(tags[Delivery::SES_TAG]).first if tags.is_a?(Hash)
  end

  # For the log: does SES send our tag back, and is it the right row's?
  # `no_row`: no row has this message id (yet). A log line must not cost us the
  # event, so whatever goes wrong here only says so.
  def tag_check(team, mail, message_id)
    tag = tag_on(mail)
    return "none" if tag.blank?
    row = delivery_for(team, message_id)
    return "no_row" if row.nil?
    (tag.to_s == row.id.to_s) ? "match" : "mismatch"
  rescue
    "not_checked"
  end

  # The row the event's tag names, if it is one of these teams' and went to
  # the event's address.
  def tagged_delivery(team_ids, mail)
    id = tag_on(mail)
    return unless id.to_s.match?(/\A\d{1,18}\z/)
    delivery = Delivery.joins(:campaign).where(campaigns: {team_id: team_ids}).find_by(id: id.to_i)
    address = delivery&.subscriber&.email.to_s.strip
    delivery if address.present? && Array(mail["destination"]).any? { it.to_s.strip.casecmp?(address) }
  end

  def configs_for_topic(topic_arn)
    return [] if topic_arn.blank?
    scope = Team::SesConfiguration.where(sns_bounce_topic_arn: topic_arn)
      .or(Team::SesConfiguration.where(sns_complaint_topic_arn: topic_arn))
    # Delivery topic was added with the Ses::SnsAutoWire rollout. The
    # column may not exist on environments that haven't run the
    # 20260518170000 migration yet — guard the lookup so the webhook
    # still works on partial schemas.
    if Team::SesConfiguration.column_names.include?("sns_delivery_topic_arn")
      scope = scope.or(Team::SesConfiguration.where(sns_delivery_topic_arn: topic_arn))
    end
    scope.order(:id).to_a
  end

  # Permanent bounces auto-unsubscribe the recipient. A single soft bounce
  # (transient) is left alone — SES will retry; if it gives up it'll send a
  # permanent bounce later. But an address that soft-bounces on several
  # campaigns in a row gets suppressed (see
  # Suppression.suppress_after_repeated_soft_bounces). The Delivery row is
  # updated for *any* bounce, hard or soft, so the postmortem reflects all
  # observed bounce events.
  #
  # SES sends both `bounceType` (Permanent / Transient / Undetermined) and
  # `bounceSubType` (MailboxFull, General, NoEmail…); we keep both.
  def handle_bounce(team, bounce, message_id)
    bounce_type = bounce["bounceType"]
    bounce_subtype = bounce["bounceSubType"]

    # SNS can deliver the same notification twice. A bounce of the same type
    # the delivery already recorded is a replay: keep the first times. A
    # permanent bounce after a soft one is new and still stamps the subscriber.
    replay = false
    update_delivery_for(team, message_id) do |delivery|
      replay = delivery.bounced_at.present? && delivery.bounce_type == bounce_type
      delivery.mark_bounced!(type: bounce_type, subtype: bounce_subtype)
    end

    handle_soft_bounce(team, bounce, bounce_subtype, message_id) if bounce_type == "Transient"

    return unless bounce_type == "Permanent"

    note_on_signup(team, message_id, :confirmation_bounced_at)
    Array(bounce["bouncedRecipients"]).each do |recipient|
      email = recipient["emailAddress"].to_s.downcase
      next if email.blank?

      # Auto-add to the suppression list FIRST so we never re-send to this
      # address even if the subscriber lookup fails (e.g. address is in the
      # audience via an inline import but the Subscriber row was already
      # purged). Idempotent — re-fires of the same SNS event are a no-op.
      Suppression.suppress(team: team, email: email, reason: "hard_bounce", source: bounce_subtype)

      subscribers_for(team, recipient["emailAddress"], message_id).each do |subscriber|
        bounced_at = (replay && subscriber.bounced_at) || Time.current
        subscriber.update!(subscribed: false, bounced_at: bounced_at)
        Rails.logger.info("[SNS:bounce] team=#{team.id} email=#{email} unsubscribed (permanent)")
      end
    end
  end

  # The message was the confirmation email of a sign-up form. Remembers the
  # first bounce or complaint, and closes a form that gets too many.
  def note_on_signup(team, message_id, column)
    return if message_id.blank?
    signup = Signup.find_by(team_id: team.id, ses_message_id: message_id)
    return if signup.nil? || signup[column]
    signup.update!(column => Time.current)
    signup.signup_form.close_if_unwanted!
  end

  # Transient bounce: no action on its own, but once the same address has
  # soft-bounced on SOFT_BOUNCE_THRESHOLD consecutive campaigns it goes on
  # the suppression list. The subscriber row is left subscribed so an
  # operator can lift the suppression without re-subscribing anyone.
  def handle_soft_bounce(team, bounce, bounce_subtype, message_id)
    Array(bounce["bouncedRecipients"]).each do |recipient|
      email = recipient["emailAddress"].to_s.downcase
      next if email.blank?

      subscribers_for(team, recipient["emailAddress"], message_id).each do |subscriber|
        row = Suppression.suppress_after_repeated_soft_bounces(team: team, subscriber: subscriber)
        if row
          Rails.logger.info("[SNS:bounce] team=#{team.id} email=#{email} suppressed (repeated soft bounce, last=#{bounce_subtype})")
        end
      end
    end
  rescue => e
    # A failure here must not fail the webhook (SNS would retry the whole
    # notification). Worst case we catch it on the next soft bounce.
    Rails.logger.warn("[SNS:bounce] repeated-soft-bounce check failed for team=#{team.id}: #{e.class}: #{e.message}")
  end

  # Reject events fire when SES refuses to send (e.g. message contains a
  # virus, or content was flagged). The destination list lives on the
  # `mail` envelope. We treat the recipient as bounced — the message
  # never made it out and won't on a resend either.
  def handle_reject(team, reject, mail, message_id)
    reason = reject["reason"]

    # A delivery already marked failed has seen this Reject: a replay keeps
    # the subscriber's first bounce time.
    replay = false
    update_delivery_for(team, message_id) do |delivery|
      replay = delivery.status == "failed"
      delivery.mark_rejected!(reason: reason)
    end

    Array(mail["destination"]).each do |raw_email|
      email = raw_email.to_s.downcase
      next if email.blank?
      subscribers_for(team, raw_email, message_id).each do |subscriber|
        bounced_at = (replay && subscriber.bounced_at) || Time.current
        subscriber.update!(subscribed: false, bounced_at: bounced_at)
        Rails.logger.info("[SNS:reject] team=#{team.id} email=#{email} unsubscribed (reason=#{reason})")
      end
    end
  end

  # Any complaint auto-unsubscribes (and we record `complained_at`). The
  # underlying email provider will already have raised our complaint
  # rate — we just want to make sure we never send to this address again.
  def handle_complaint(team, complaint, message_id)
    note_on_signup(team, message_id, :complained_at)

    # A complaint the delivery already recorded is a replay: keep the first times.
    replay = false
    update_delivery_for(team, message_id) do |delivery|
      replay = delivery.complained_at.present?
      delivery.mark_complained!
    end

    feedback_type = complaint["complaintFeedbackType"]

    Array(complaint["complainedRecipients"]).each do |recipient|
      email = recipient["emailAddress"].to_s.downcase
      next if email.blank?

      # Complaints are a stronger signal than bounces — the recipient
      # actively flagged us. Add to the suppression list unconditionally so
      # no future campaign can re-add this address. Idempotent on re-fires.
      Suppression.suppress(team: team, email: email, reason: "complaint", source: feedback_type)

      subscribers_for(team, recipient["emailAddress"], message_id).each do |subscriber|
        complained_at = (replay && subscriber.complained_at) || Time.current
        subscriber.update!(subscribed: false, complained_at: complained_at)
        Rails.logger.info("[SNS:complaint] team=#{team.id} email=#{email} unsubscribed (complaint)")
      end
    end
  end

  # Delivery events confirm SES handed the message off to the receiving MTA.
  # No subscriber-side action; this exists purely to stamp the Delivery row
  # so the postmortem can show a delivered count.
  def handle_delivery(team, message_id)
    update_delivery_for(team, message_id, &:mark_delivered!)
    Rails.logger.info("[SNS:delivery] team=#{team.id} message_id=#{message_id.inspect}")
  end

  # The team's subscribers an event's address belongs to, whatever the capitals
  # (see Subscriber.with_email). A row stored in some other spelling, or with
  # stray spaces, is still found when it's the subscriber this message was
  # sent to.
  def subscribers_for(team, address, message_id)
    address = address.to_s
    matches = team.subscribers.with_email(address)
    recipient = delivery_for(team, message_id)&.subscriber
    if recipient && recipient.email.strip.casecmp?(address)
      matches = matches.or(team.subscribers.where(id: recipient.id))
    end
    matches
  end

  # Called once per recipient and again for the delivery update, so keep the
  # row for the rest of this request.
  def delivery_for(team, message_id)
    return if message_id.blank?
    @deliveries ||= {}
    @deliveries.fetch([team.id, message_id]) do
      @deliveries[[team.id, message_id]] =
        Delivery.joins(:campaign).where(campaigns: {team_id: team.id}).find_by(ses_message_id: message_id)
    end
  end

  # Find the Delivery row by SES MessageId and yield it for in-place update.
  # Scoped to the team that owns the SNS topic (H2): without this, a
  # malicious tenant could craft a payload referencing another team's
  # ses_message_id and corrupt their campaign postmortem. If no row matches
  # for THIS team (legit cases: event from before this rollout, parallel
  # system, or — now — a cross-tenant probe we're correctly ignoring), log
  # + skip; subscriber-flag updates in the caller still proceed.
  def update_delivery_for(team, message_id)
    return if message_id.blank?
    delivery = delivery_for(team, message_id)
    if delivery.nil?
      Rails.logger.info("[SNS] no Delivery match for team=#{team.id} message_id=#{message_id.inspect}")
      return
    end
    yield delivery
  rescue => e
    # Don't let a delivery update error fail the webhook — SNS will retry
    # the whole notification and we'd then double-apply the subscriber flag.
    Rails.logger.warn("[SNS] failed to update Delivery message_id=#{message_id.inspect}: #{e.class}: #{e.message}")
  end

  # H3 — verify the payload was signed by Amazon SNS. Returns false (and
  # the controller 400s) on any failure; returns true if verification is
  # explicitly disabled for the current test (see
  # `skip_signature_verification`). Verifier instance is cached on the
  # class so cert PEM downloads are amortized across requests.
  def sns_signature_authentic?(body)
    return true if self.class.skip_signature_verification

    Webhooks::Ses::SnsController.message_verifier.authentic?(body)
  rescue => e
    Rails.logger.warn("[SNS] verifier raised #{e.class}: #{e.message}")
    false
  end
end
