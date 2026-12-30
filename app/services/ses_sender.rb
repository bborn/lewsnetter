# SesSender wraps AWS SES v2's SendEmail API. The job owns batching and stats;
# SesSender owns the per-recipient render + SES call.
#
# Per-tenant SES: the client comes from `Ses::ClientFor.call(campaign.team)`
# which reads that team's `Team::SesConfiguration`. Each tenant brings their
# own AWS credentials, so reputation is per-tenant and we don't need a global
# AWS account configured for MVP.
#
# Stub mode: when a team has no SES configured (dev/test or a brand-new
# tenant) we log a preview and return synthetic message ids so the rest of
# the pipeline (job, stats, status transitions) runs end-to-end. The
# `Rails.application.config.ses_client = :stub` override is also honored for
# tests that want to force stub behavior even when a config exists. Outside
# development and test there is no stub: the send is refused, so nobody is
# told an email went out when it didn't.
#
# Refused emails: every marketing email needs an unsubscribe link and a postal
# address (CampaignSendCheck). One that comes out without them isn't sent, and
# neither is anyone after it in the batch. They're returned in `refused` with
# no Delivery row, so they can still get the email once it's fixed.
#
# Failed sends (Ses::SendError): an email is only sent again after SES said it
# didn't take it. Too fast, or no connection: wait and try again, RETRY_WAITS.
# If that doesn't help, or the whole account can't send, the send stops and
# the rest are returned in `refused`, `retry_later` saying which it was. An
# email SES refuses for itself is `failed`. When SES doesn't answer, the
# person may have the email: `failed` too, listed in `unconfirmed`, and
# nobody may send it again. After UNKNOWN_LIMIT of those in a row SES is down,
# so the send stops for now and keeps the rest of the list for later.
#
# In a new AWS account SES refuses everyone the team hasn't verified. They
# aren't failed: they stay in `refused`, the others in the batch still go out,
# and the send stops there (or after UNKNOWN_LIMIT of them in a row), until
# Amazon has approved the account.
#
# Pace: every email takes the next free slot of its AWS account (Ses::Pace), so
# all senders together stay under the account's own limit.
#
# An email that can't be built is `failed` for that person only, because their
# own details can be the cause. If it is too large, takes too long or ends the
# compiler, and so does the same email for someone with no details, it stops
# the send instead.
#
# No Delivery row, no email. The row is what keeps the next run from mailing
# someone twice, so when it can't be written the send stops for now too.
#
# Delivery records: every per-recipient attempt — success, failure, or stub —
# writes a `Delivery` row. The row's `ses_message_id` is the join key SNS
# event-publishing webhooks use to update the row with bounce/complaint/
# delivered events. Failed sends still get a row (status="failed") so the
# postmortem aggregations match the audience size.
class SesSender
  # `already_delivered`: subscribers skipped because a Delivery row for this
  # campaign already existed (another run got there first). Nothing was sent.
  # `refused`: subscribers not mailed because the team has something to fix
  # first; `refusal` says what, and `retry_later` that it should pass by itself.
  # `daily_limit`: because the AWS account has sent all it may in 24 hours.
  # `interrupted`: the app is stopping. Nobody in `refused` was mailed.
  # `failed`: hashes of subscriber, error and kind (Delivery::FAILURE_KINDS).
  Result = Struct.new(:message_ids, :failed, :suppressed, :delivery_write_errors, :already_delivered,
    :refused, :refusal, :retry_later, :daily_limit, :interrupted, keyword_init: true) do
    # The people who may or may not have been mailed.
    def unconfirmed = failed.select { |failure| failure[:kind] == "unknown" }.map { |failure| failure[:subscriber] }
  end

  # Seconds to wait before each new try. A test send has someone waiting for
  # the page, so it only gets the first two.
  RETRY_WAITS = [1, 2, 4, 8].freeze
  UNKNOWN_LIMIT = 3
  # How long sequences on the same AWS account wait after Amazon turned it away:
  # for now, or until someone does something about it.
  HOLD = 1.minute
  LONG_HOLD = 1.hour
  # Someone is waiting for the page. SES accepts a short burst.
  LONGEST_TEST_WAIT = 2
  NOT_ANSWERING = "Amazon SES stopped answering."
  SANDBOX = "This AWS account is still in the Amazon SES sandbox, so it can only email addresses you've verified. " \
    "Ask Amazon for production access in the SES console, then send the rest."
  NOT_RECORDED = "We couldn't save who was being emailed, so the send stopped before mailing anyone twice."

  # The value RFC 8058 fixes for List-Unsubscribe-Post.
  ONE_CLICK = "List-Unsubscribe=One-Click"

  # Raised by build_delivery when the unique index on
  # deliveries(campaign_id, subscriber_id) says this subscriber already has
  # a row for this broadcast.
  class AlreadyDelivered < StandardError; end

  # Raised when another run dealt with this row while we waited to try again.
  class TakenOver < StandardError; end

  class << self
    # preview_identity puts one subscriber's email and external ID into the
    # rendered body. It's only for Preview as: one unsaved stand-in that
    # delivers to the author. On any other send every recipient would get
    # that subscriber's details.
    def check_preview_identity!(campaign, subscribers, preview_identity)
      if subscribers.size != 1 || subscribers.first.persisted? || preview_identity.team_id != campaign.team_id
        raise ArgumentError, "preview_identity is only for a single unsaved preview recipient on the campaign's team"
      end
    end

    # campaign: Campaign with a body, and a sender_address unless it is a test
    # subscribers: enumerable of Subscriber records
    # stopping: called before each email; true when the app is shutting down
    def send_bulk(campaign:, subscribers:, preview_identity: nil, stopping: nil)
      subscribers = Array(subscribers)
      check_preview_identity!(campaign, subscribers, preview_identity) if preview_identity
      if subscribers.empty?
        return Result.new(message_ids: [], failed: [], suppressed: [], delivery_write_errors: 0, already_delivered: [], refused: [])
      end

      team = campaign.team

      # The campaign model keeps the sender within the team; this is the last
      # check before SES, so a row that slipped past it can't send as
      # another tenant's address.
      if campaign.sender_address && campaign.sender_address.team_id != team.id
        Rails.logger.error(
          "[SesSender] refused sender_address=#{campaign.sender_address_id} " \
          "team=#{campaign.sender_address.team_id} for campaign=#{campaign.id} team=#{team.id}"
        )
        return Result.new(
          message_ids: [],
          failed: subscribers.map { |s| {subscriber: s, error: "sender address belongs to another team"} },
          suppressed: [], delivery_write_errors: 0, already_delivered: [], refused: []
        )
      end

      if (refusal = CampaignSendCheck.team_problem(team) || CampaignSendCheck.blocks_problem(campaign))
        Rails.logger.error("[SesSender] refused campaign=#{campaign.id} team=#{team.id}: #{refusal}")
        return Result.new(
          message_ids: [], failed: [], suppressed: [], delivery_write_errors: 0, already_delivered: [],
          refused: subscribers, refusal: refusal, retry_later: refusal == CampaignSendCheck::COMPILER_DOWN
        )
      end

      client, stub_mode = resolve_client(team)
      pace = note(team) { Ses::Pace.for(team) } unless stub_mode
      # A new draft has no sender yet. A test of it goes out all the same.
      sender = campaign.sender_address || (team.usual_sender unless subscribers.any?(&:persisted?))
      if sender.nil? && !stub_mode
        refusal = subscribers.any?(&:persisted?) ? CampaignSendCheck.sender_problem(campaign) : CampaignSendCheck::NO_TEST_SENDER
        return Result.new(message_ids: [], failed: [], suppressed: [], delivery_write_errors: 0, already_delivered: [], refused: subscribers, refusal: refusal)
      end
      from_address = sender&.formatted_from_address
      configuration_set_name = resolve_configuration_set_name(team)
      ensure_configuration_set(team, configuration_set_name) unless stub_mode

      # Pre-compute the suppression set for this batch BEFORE iterating, so
      # we never hand a known-bad address to SES. One indexed query per batch
      # (using deterministic-encrypted email lookup) — cheap even on the
      # largest batches, and avoids loading 11k rows just to do a Set check.
      batch_emails = subscribers.map { |s| s.email.to_s.strip.downcase }.uniq.reject(&:blank?)
      suppressed_set = Suppression.for_team_emails(team, batch_emails)

      message_ids = []
      failed = []
      suppressed = []
      already_delivered = []
      delivery_write_errors = 0
      refused = []
      refusal = nil
      retry_later = false
      daily_limit = false
      interrupted = false
      unknown_in_a_row = 0
      unverified = []
      unverified_in_a_row = 0
      only_theirs_when_too_large = false
      marketing = campaign.marketing?
      # Added by a form without a confirmation email, and not emailed since.
      never_asked = Signup.where(subscriber_id: subscribers.filter_map(&:id), state: "added", confirmation_sent_at: nil).index_by(&:subscriber_id)

      subscribers.each_with_index do |subscriber, index|
        if stopping&.call
          interrupted = true
          refused = subscribers.drop(index)
          break
        end

        # A campaign only ever mails its own team's subscribers. The audience
        # query already scopes by team; this is the last check before SES, so
        # a scoping bug upstream can't mail another tenant's list.
        if subscriber.persisted? && subscriber.team_id != team.id
          Rails.logger.error(
            "[SesSender] refused subscriber=#{subscriber.id} team=#{subscriber.team_id} " \
            "for campaign=#{campaign.id} team=#{team.id}"
          )
          failed << {subscriber: subscriber, error: "subscriber belongs to another team"}
          next
        end

        email_key = subscriber.email.to_s.strip.downcase
        if suppressed_set.include?(email_key)
          # Record a Delivery row so per-campaign analytics can explain why
          # this person got nothing. We use a dedicated "suppressed" status
          # rather than "failed" so the postmortem can show it separately
          # (suppressed != something-went-wrong; the system worked).
          if subscriber.persisted? &&
              record_suppressed_delivery(campaign: campaign, subscriber: subscriber) == :already_delivered
            already_delivered << subscriber
          else
            suppressed << subscriber
          end
          next
        end

        # Phase 2: create the Delivery row BEFORE rendering so the renderer
        # can embed the row's tracking_token in the open pixel + click URLs.
        # The row starts as "preparing", becomes "sending" right before the
        # email goes to SES, and then "sent" with the message id, or "failed".
        # A unique-index hit means this subscriber already has a row for this
        # broadcast, so they've been handled and must not be mailed again.
        # Any other error means there's no row, and then nobody is mailed.
        #
        # Test sends and "preview as" pass an unsaved stand-in Subscriber.
        # They get no Delivery row: creating one would autosave the stand-in
        # as a real subscribed row, and its Delivery would then count the
        # author as already sent when the real campaign goes out.
        delivery =
          if subscriber.persisted?
            begin
              build_delivery(campaign: campaign, subscriber: subscriber)
            rescue AlreadyDelivered
              already_delivered << subscriber
              next
            rescue => e
              Rails.logger.error(
                "[SesSender] failed to create Delivery for subscriber=#{subscriber.id} " \
                "campaign=#{campaign.id}: #{e.class}: #{e.message}"
              )
              delivery_write_errors += 1
              # Deleted while the batch was going out: nothing wrong with the rest.
              unless Subscriber.exists?(subscriber.id)
                failed << {subscriber: subscriber, error: "the subscriber was deleted"}
                next
              end
              refusal = NOT_RECORDED
              retry_later = true
              refused = subscribers.drop(index)
              break
            end
          end

        if delivery && !campaign.sequence? && address_taken?(delivery, subscriber)
          discard_delivery(delivery)
          already_delivered << subscriber
          next
        end

        # Test sends and previews go to the author, who may still be writing
        # the footer, so only a real recipient's email has to pass the check.
        problems = []
        tried_again = false
        rendered =
          begin
            CampaignRenderer.new(
              campaign: campaign, subscriber: subscriber, delivery: delivery, preview_identity: preview_identity,
              for_send: subscriber.persisted?, refuse_url: never_asked[subscriber.id]&.then { "#{it.confirmation_url}/stop" }
            ).call.tap do |result|
              problems = CampaignSendCheck.content_problems(campaign, result) if subscriber.persisted?
            end
          rescue MjmlCompiler::TooLarge, EmailBlocks::Worker::TooSlow, EmailBlocks::Worker::Died => e
            # Their own details can cause this, and then only they miss out. If
            # it happens to everyone, the send stops. Whether everyone's email
            # is too large can't change during a batch, so that is asked once.
            # Node can start to die or slow down at any moment, so that is
            # asked each time.
            Rails.logger.error("[SesSender] couldn't build the email for subscriber=#{subscriber.id} campaign=#{campaign.id}: #{e.message}")
            too_large = e.is_a?(MjmlCompiler::TooLarge)
            build_problem = CampaignSendCheck.build_problem(campaign) unless too_large && only_theirs_when_too_large
            if build_problem
              refusal = build_problem
              retry_later = refusal == CampaignSendCheck::COMPILER_DOWN
              refused = subscribers.drop(index)
              discard_delivery(delivery)
              break
            end
            only_theirs_when_too_large ||= too_large
            # The trouble may have passed just before the other email was built.
            if !too_large && !tried_again
              tried_again = true
              retry
            end
            failed << {subscriber: subscriber, error: "render_failed: #{e.message}", kind: "not_rendered"}
            mark_delivery_failed(delivery, "render_failed: #{e.message}", "not_rendered")
            next
          rescue EmailBlocks::Worker::Unavailable => e
            # It would be for the next person too, 10 seconds each.
            Rails.logger.error("[SesSender] campaign=#{campaign.id}: #{e.message}")
            refusal = CampaignSendCheck::COMPILER_DOWN
            retry_later = true
            refused = subscribers.drop(index)
            discard_delivery(delivery)
            break
          rescue => e
            Rails.logger.warn(
              "[SesSender] render failed for subscriber=#{subscriber.id} " \
              "campaign=#{campaign.id}: #{e.class}: #{e.message}"
            )
            failed << {subscriber: subscriber, error: "render_failed: #{e.message}", kind: "not_rendered"}
            mark_delivery_failed(delivery, "render_failed: #{e.message}", "not_rendered")
            next
          end

        if problems.any?
          refusal = problems.join(" ")
          refused = subscribers.drop(index)
          Rails.logger.error("[SesSender] refused subscriber=#{subscriber.id} campaign=#{campaign.id}: #{refusal}")
          discard_delivery(delivery)
          break
        end

        wait_for_slot(pace, subscriber)
        begin
          if delivery && !with_database_retries { delivery.start_sending! }
            already_delivered << subscriber
            next
          end
        rescue ActiveRecord::StatementInvalid => e
          Rails.logger.error("[SesSender] couldn't start Delivery id=#{delivery.id}: #{e.class}: #{e.message}")
          delivery_write_errors += 1
          refusal = NOT_RECORDED
          retry_later = true
          refused = subscribers.drop(index)
          discard_delivery(delivery)
          break
        end

        if stub_mode
          Rails.logger.info(
            %([SES STUB] to=#{subscriber.email} subject=#{rendered.subject.inspect} ) +
              %(html_preview=#{rendered.html.to_s[0, 200].inspect})
          )
          stub_id = "stub-#{SecureRandom.hex(8)}"
          message_ids << stub_id
          finalize_sent_delivery(delivery, ses_message_id: stub_id)
          note_first_email(never_asked[subscriber.id], stub_id)
          next
        end

        begin
          # Always include the text part; only include the HTML part when the
          # renderer produced one. Plain-text-only campaigns return html=nil,
          # so they go out as a true text/plain message (no multipart HTML).
          email_body = {text: {data: rendered.text}}
          email_body[:html] = {data: rendered.html} if rendered.html.present?

          send_args = {
            from_email_address: from_address,
            destination: {to_addresses: [subscriber.email]},
            content: {
              simple: {
                subject: {data: rendered.subject},
                body: email_body
              }
            }
          }
          # Reply-To comes from the sender address; omitted when blank.
          send_args[:content][:simple][:headers] = unsubscribe_headers(rendered.unsubscribe_url) if marketing || never_asked.key?(subscriber.id)
          reply_to_addresses = sender&.reply_to_addresses
          send_args[:reply_to_addresses] = reply_to_addresses if reply_to_addresses.present?
          # Attaching the configuration set is what makes SES publish bounce/
          # complaint events to SNS. Without this argument, SES still sends,
          # but our webhook never sees the bounce.
          send_args[:configuration_set_name] = configuration_set_name if configuration_set_name.present?
          # A test send has no row.
          send_args[:email_tags] = [{name: Delivery::SES_TAG, value: delivery.id.to_s}] if delivery
          # A sequence step has a queue of others behind it.
          patient = subscriber.persisted? && !campaign.sequence?
          response = send_email(client, send_args, delivery: delivery, pace: pace, subscriber: subscriber,
            waits: patient ? RETRY_WAITS : RETRY_WAITS.first(2))
          message_ids << response.message_id
          note(pace) { pace.answered! }
          unknown_in_a_row = 0
          unverified_in_a_row = 0
          finalize_sent_delivery(delivery, ses_message_id: response.message_id)
          note_first_email(never_asked[subscriber.id], response.message_id)
        rescue TakenOver
          already_delivered << subscriber
        rescue => e
          Rails.logger.warn(
            "[SesSender] SES send failed for subscriber=#{subscriber.id} " \
            "campaign=#{campaign.id}: #{e.class}: #{e.message}"
          )
          error = Ses::SendError.new(e, from: sender&.email)
          note(pace) do
            if error.holds_account? then pace.hold!(error.reason, (error.kind == :wait) ? HOLD : LONG_HOLD)
            elsif error.kind == :unknown then pace.unanswered!(NOT_ANSWERING)
            elsif error.service_error? then pace.answered!
            end
          end
          forget_configuration_set_check(team, e)
          if error.account_wide?
            refusal = error.reason
            retry_later = error.kind == :wait
            daily_limit = error.daily_limit?
            refused = subscribers.drop(index)
            discard_delivery(delivery)
            break
          end
          # A test send keeps its error, which names the address.
          if error.recipient_not_verified? && subscriber.persisted?
            discard_delivery(delivery)
            unverified << subscriber
            next if (unverified_in_a_row += 1) < UNKNOWN_LIMIT
            refused = subscribers.drop(index + 1)
            break
          end
          unverified_in_a_row = 0
          failed << {subscriber: subscriber, error: e.message, kind: error.kind.to_s}
          mark_delivery_failed(delivery, e.message, error.kind.to_s)
          unknown_in_a_row = (error.kind == :unknown) ? unknown_in_a_row + 1 : 0
          if unknown_in_a_row >= UNKNOWN_LIMIT
            refusal = NOT_ANSWERING
            retry_later = true
            refused = subscribers.drop(index + 1)
            break
          end
        end
      end

      if unverified.any?
        refusal ||= SANDBOX
        refused = unverified + refused
      end

      Result.new(
        message_ids: message_ids,
        failed: failed,
        suppressed: suppressed,
        delivery_write_errors: delivery_write_errors,
        already_delivered: already_delivered,
        refused: refused,
        refusal: refusal,
        retry_later: retry_later,
        daily_limit: daily_limit,
        interrupted: interrupted
      )
    end

    # Its own method so tests don't have to wait.
    def pause(seconds) = sleep(seconds)

    # SQLite lets in one writer at a time, so a write can fail just because
    # the others were busy.
    def with_database_retries
      tries = 0
      begin
        yield
      rescue ActiveRecord::RecordNotUnique, ActiveRecord::InvalidForeignKey
        raise
      rescue ActiveRecord::StatementInvalid
        raise if (tries += 1) > 2
        pause(1)
        retry
      end
    end

    # The pace only keeps us from asking Amazon too often. Amazon still says no
    # when we do, so a busy database mustn't stop the send here.
    def note(present)
      yield if present
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.warn("[SesSender] couldn't update the pace: #{e.class}: #{e.message}")
      nil
    end

    # Returns [client_or_nil, stub_mode_bool]. We're in stub mode when either:
    #   1. The global override `Rails.application.config.ses_client = :stub`
    #      is set — preserved so existing tests can force stub mode.
    #   2. The team has no SES configuration (NotConfigured) — every brand-new
    #      team starts here until they paste credentials.
    def resolve_client(team)
      global = Rails.application.config.respond_to?(:ses_client) ? Rails.application.config.ses_client : nil
      return [nil, true] if global == :stub

      begin
        [Ses::ClientFor.call(team, retries: false), false]
      rescue Ses::ClientFor::NotConfigured
        Rails.logger.info(
          "[SesSender] team #{team.id} has no SES config — running in stub mode."
        )
        [nil, true]
      end
    end

    # Per-team override falls back to the shared default. We treat blank as
    # "use the default" so an empty string in the DB doesn't disable event
    # publishing.
    def resolve_configuration_set_name(team)
      configured = team.ses_configuration&.configuration_set_name.presence
      configured || "lewsnetter-default"
    end

    # SES rejects a send that names a configuration set the account doesn't
    # have, so create it if it's missing. SES allows one lookup per second and
    # a sequence step is a batch of one, so the check is recorded and not
    # repeated for every batch. Team::SesConfiguration drops the record when
    # the keys, region or set name change.
    #
    # Everything that names the set in a send calls this first, so
    # Signups::ConfirmationSender does too.
    #
    # This never stops a send. The set can exist even if the IAM policy
    # doesn't allow looking it up, so a refusal is recorded too. If the set is
    # missing after all, forget_configuration_set_check makes the next batch
    # check again.
    def ensure_configuration_set(team, name)
      config = team.ses_configuration
      return if config.configuration_set_checked_at?

      begin
        Ses::ConfigurationSet.find_or_create(client: Ses::ClientFor.call(team, quick: true), name: name)
      rescue Aws::SESV2::Errors::AccessDeniedException => e
        Rails.logger.warn("[SesSender] team #{team.id} can't check configuration set #{name}, sending anyway: #{e.message}")
      end
      config.update_column(:configuration_set_checked_at, Time.current)
    rescue => e
      Rails.logger.warn("[SesSender] configuration set check failed for team #{team.id}, sending anyway: #{e.class}: #{e.message}")
    end

    # The only thing a send names that SES can fail to find is the set.
    def forget_configuration_set_check(team, error)
      return unless error.is_a?(Aws::SESV2::Errors::NotFoundException)
      config = team.ses_configuration
      config.update_column(:configuration_set_checked_at, nil) if config.configuration_set_checked_at?
    rescue => e
      Rails.logger.warn("[SesSender] failed to clear the configuration set check for team #{team.id}: #{e.class}: #{e.message}")
    end

    private

    # SES has just said it didn't take the email, so the row goes back to
    # "preparing" for the wait. A worker that dies there leaves a row that says
    # nothing was sent, and the person still gets the email later.
    def send_email(client, send_args, waits:, delivery:, pace:, subscriber:)
      waits = waits.dup
      begin
        client.send_email(**send_args)
      rescue => e
        error = Ses::SendError.new(e)
        note(pace) { pace.slow_down! } if error.too_fast?
        raise unless error.kind == :wait && waits.any?
        put_back = back_to_preparing(delivery)
        pause(waits.shift)
        wait_for_slot(pace, subscriber)
        raise TakenOver if put_back && !start_sending_again(delivery, e)
        retry
      end
    end

    def wait_for_slot(pace, subscriber)
      note(pace) { pace.wait_for_slot(longest: subscriber.persisted? ? nil : LONGEST_TEST_WAIT) }
    end

    def back_to_preparing(delivery)
      delivery&.back_to_preparing!
    rescue => e
      Rails.logger.warn("[SesSender] couldn't put Delivery id=#{delivery.id} back: #{e.class}: #{e.message}")
      false
    end

    # If the row can't be claimed again, SES's own answer still stands: this
    # email wasn't sent.
    def start_sending_again(delivery, answer)
      with_database_retries { delivery.start_sending! }
    rescue ActiveRecord::ActiveRecordError
      raise answer
    end

    # The inbox's own unsubscribe button. The link is the one in the email;
    # UnsubscribeController takes the POST without a login.
    def unsubscribe_headers(url)
      [
        {name: "List-Unsubscribe", value: "<#{url}>"},
        {name: "List-Unsubscribe-Post", value: ONE_CLICK}
      ]
    end

    # Phase 2: split row creation from row finalization so the renderer can
    # see the persisted Delivery (and use its id in the tracking token) BEFORE
    # we hand off to SES. The row starts as "preparing" and is then promoted
    # to a real sent/failed row by the helpers below.
    #
    # Raises when the row can't be saved, and the caller must not send then.
    def build_delivery(campaign:, subscriber:)
      with_database_retries do
        Delivery.create!(
          campaign: campaign,
          subscriber: subscriber,
          status: "preparing",
          ses_message_id: nil,
          sent_at: nil
        )
      end
    rescue ActiveRecord::RecordNotUnique
      raise AlreadyDelivered
    end

    # One address can be on two subscriber rows. SendCampaignJob sends to one of
    # them, but it knows only its own run's, and a stalled run may be sending
    # to the other right now. Of two that start together, the older row goes.
    def address_taken?(delivery, subscriber)
      twins = Subscriber.where(team_id: subscriber.team_id).with_email(subscriber.email).where.not(id: subscriber.id).ids
      return false if twins.empty?
      Delivery.where(campaign_id: delivery.campaign_id, subscriber_id: twins)
        .where("status != 'preparing' OR id < ?", delivery.id).exists?
    end

    # For someone who wasn't mailed and still should be. A row that can't be
    # removed goes back to "preparing", which the next run mails. If that fails
    # too, they count as "not confirmed".
    #
    # If another run has finished the campaign meanwhile, no next run comes. The
    # row stays, as the only sign of this person.
    def discard_delivery(delivery)
      return if delivery.nil?
      with_database_retries do
        Delivery.transaction do
          next unless Delivery.in_progress.exists?(delivery.id)
          next delivery.destroy! unless Campaign.where(id: delivery.campaign_id, status: "sent").exists?
          Delivery.where(id: delivery.id).close_unsent!
        end
      end
    rescue => e
      Rails.logger.error("[SesSender] couldn't remove Delivery id=#{delivery.id}: #{e.class}: #{e.message}")
      back_to_preparing(delivery)
    end

    # Stamp the row as sent + tag with the SES (or stub) message id. Skips
    # validations/callbacks — we already validated on create and don't want to
    # re-fire any per-save side effects.
    def finalize_sent_delivery(delivery, ses_message_id:)
      return if delivery.nil?
      with_database_retries do
        delivery.save_answer!(
          ses_message_id: ses_message_id,
          sent_at: Time.current,
          status: "sent",
          failure_kind: nil,
          error_message: nil
        )
      end
    rescue => e
      Rails.logger.warn(
        "[SesSender] failed to finalize sent Delivery id=#{delivery.id}: #{e.class}: #{e.message}"
      )
    end

    # So that a bounce or a complaint about it counts for the form
    # (SignupForm#close_if_unwanted!). The email has gone out, so a mistake here
    # must not stop the others.
    def note_first_email(signup, message_id)
      return if signup.nil?
      with_database_retries { signup.update_columns(ses_message_id: message_id, confirmation_sent_at: Time.current) }
    rescue => e
      Rails.logger.warn("[SesSender] couldn't note the first email of signup=#{signup.id}: #{e.class}: #{e.message}")
    end

    # Write a Delivery row stamped "suppressed" so per-campaign analytics has
    # something to point at when explaining "audience said N, but only N-K
    # got mail." No SES call, no sent_at — just the breadcrumb.
    def record_suppressed_delivery(campaign:, subscriber:)
      Delivery.create!(
        campaign: campaign,
        subscriber: subscriber,
        status: "suppressed",
        error_message: "address on suppression list",
        ses_message_id: nil,
        sent_at: nil
      )
    rescue ActiveRecord::RecordNotUnique
      :already_delivered
    rescue => e
      Rails.logger.warn(
        "[SesSender] failed to record suppressed Delivery for subscriber=#{subscriber.id} " \
        "campaign=#{campaign.id}: #{e.class}: #{e.message}"
      )
      nil
    end

    def mark_delivery_failed(delivery, error_message, kind)
      return if delivery.nil?
      with_database_retries do
        delivery.save_answer!(
          status: "failed",
          failure_kind: kind,
          error_message: error_message
        )
      end
    rescue => e
      Rails.logger.warn(
        "[SesSender] failed to mark Delivery id=#{delivery.id} failed: #{e.class}: #{e.message}"
      )
    end
  end
end
