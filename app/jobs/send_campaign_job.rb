# Sends a Campaign: transitions draft -> sending, batches subscribers 50 at a
# time, calls SesSender, and updates campaign.stats. On completion we set
# status=sent + sent_at. On invalid predicate we set status=failed and record
# the error in campaign.stats["errors"] without re-raising. On any other
# unexpected exception we set status=failed and re-raise so the queue retries
# / surfaces the failure.
#
# Resume: `perform(id, resume: true)` picks up a failed or stuck send (see
# Campaign#resumable?). Every send, fresh or resumed, skips subscribers who
# already have a Delivery for the campaign, and the unique index on
# deliveries(campaign_id, subscriber_id) backs that up, so nobody is mailed
# the same broadcast twice.
#
# Something to fix first (CampaignSendCheck: no SES, no unsubscribe link, no
# postal address) stops the send before anyone is mailed. A fresh or scheduled
# campaign goes back to draft with the reason in unscheduled_reason. A resume
# stays failed, with the reason in stats["blocked_reason"]. So does a send
# where a later recipient's email comes out without them: it stops there, and
# a resume carries on once the email is fixed.
#
# When SES turns the whole account away for now (too fast, no connection, no
# answers), the send stops as failed and carries on by itself after the next of
# RESUME_WAITS: ScheduledCampaignDispatchJob resumes it at campaign.resume_at.
# Nobody is lost and nobody is mailed twice, because the people SES turned
# away have no Delivery. Editing the campaign, its template, sender or segment
# clears resume_at, so a half-finished edit never goes out by itself. A change
# made while the send was still running does the same, in carry_on_later.
#
# A busy database stops the send the same way, after a few tries.
#
# A deploy stops the app in the middle of a send. A run that is told so
# finishes the email it's on and hands the campaign to a new job. If it's cut
# off instead, the queue starts the same job again. That one waits until the
# campaign has been quiet for QUIET_FOR, so the old copy is gone, and carries
# on. A run whose worker died without either is resumed by
# ScheduledCampaignDispatchJob, a few times at most if it gets nowhere. All
# three wait for a person if the template, sender or segment has changed.
#
# A run that goes quiet for Campaign::STUCK_SENDING_AFTER can be resumed, and
# may still wake up later. sending_job_id says whose send it is now ("job:run",
# because a restarted job keeps its id): a run that lost it leaves the campaign
# alone and stops after its batch.
#
# Only so many campaigns go out at once (Campaign#room_to_send?). One that a
# person starts when there's no room becomes scheduled, or due to resume, and
# the scheduler starts it when another has finished.
#
# A campaign that is bigger than what its AWS account may still send today
# (Ses::DailyLimit) isn't started, unless a person chose to spread it over
# several days. Then a run sends one part, stops as failed, and resume_at
# brings the next part a day later. Whoever isn't in a part has no Delivery, so
# the next run finds them. stats["left_today"] is what the part has left.
#
# The team's marketing send gap (MarketingSendGap): anyone whose last
# marketing email was too recent is skipped, not delayed. They get a
# Delivery with status "skipped", which keeps a resume from mailing them
# later and lets the postmortem count them (stats["gap_skipped"]). A batch
# is claimed before any of it is mailed, so a worker killed mid-batch leaves
# claims behind. Each claim names the campaign, and the resume takes its own
# back instead of skipping the people that run never reached.
class SendCampaignJob < ApplicationJob
  BATCH_SIZE = 50
  # Counted from the last time the send got anywhere.
  RESUME_WAITS = [5.minutes, 15.minutes, 1.hour, 3.hours].freeze
  QUIET_FOR = 1.minute
  # From the end of a part, because Amazon counts the last 24 hours. If there
  # was too little left to send any, something else is using the account.
  NEXT_PART = 24.hours
  LOOK_AGAIN = 1.hour
  KEEPS_STOPPING = "This send kept stopping partway without mailing anyone, so it waits for you to press Resume."
  CUT_OFF = "The app stopped in the middle of this send, so it waits for you to press Resume."
  CHANGED = "Its template, sender or segment changed while it was sending, so it waits for you to press Resume."

  queue_as :campaigns

  def perform(campaign_id, resume: false, from_scheduler: false)
    campaign = Campaign.find(campaign_id)
    return carry_on(campaign) if cut_off?(campaign)

    if claimable?(campaign, resume: resume, from_scheduler: from_scheduler)
      if (problem = CampaignSendCheck.new(campaign).problem)
        return refuse_send(campaign, problem, resume: resume, from_scheduler: from_scheduler)
      end
      Ses::Pace.refresh(campaign.team) if campaign.room_to_send?
    end

    unless claim_campaign(campaign, resume: resume, from_scheduler: from_scheduler)
      Rails.logger.warn("[SendCampaignJob] Campaign #{campaign.id} not claimed (status=#{campaign.status}, audience_confirmed=#{campaign.audience_confirmed?}); skipping.")
      return
    end

    send_claimed_campaign(campaign)
  rescue ActiveRecord::RecordInvalid => e
    # Something it needs was removed since it stopped. Say so and wait for a
    # person, or the scheduler would try again every minute.
    raise unless resume && campaign.reload.resumable?
    campaign.block_resume!(e.message)
  end

  private

  # This job had the campaign before the app was restarted, or was handed it.
  def cut_off?(campaign) = campaign.sending? && campaign.sending_job_id.to_s.start_with?("#{job_id}:")

  def carry_on(campaign)
    # A job from before campaigns had their own queue would stay on the old one.
    return retry_job(wait: QUIET_FOR, queue: :campaigns) unless quiet?(campaign)

    Ses::Pace.refresh(campaign.team) if campaign.spread_over_days?
    send_claimed_campaign(campaign) if claim_campaign(campaign, resume: true, from_scheduler: true)
  end

  # Is the copy of this job that had it before gone?
  def quiet?(campaign)
    campaign.sending_job_id == handed_to(job_id) || campaign.last_send_activity_at <= QUIET_FOR.ago
  end

  # The app is stopping. The rest of the list goes to a job that starts when
  # it's back. Queued as a resume: if a person has put the campaign back to
  # draft by then, it mustn't go out.
  def hand_over(campaign)
    successor = self.class.new(campaign.id, resume: true, from_scheduler: true)
    successor.enqueue if still_ours(campaign) { campaign.update_columns(sending_job_id: handed_to(successor.job_id), updated_at: Time.current) }
  end

  def handed_to(id) = "#{id}:handed-over"

  def run = @run ||= "#{job_id}:#{SecureRandom.hex(4)}"

  def send_claimed_campaign(campaign)
    # A resume keeps counting from where the interrupted run left off; a
    # fresh send was reset to zero by the claim.
    sent_count = campaign.stats["sent"].to_i
    failed_count = campaign.stats["failed"].to_i
    suppressed_count = campaign.stats["suppressed"].to_i
    duplicate_count = campaign.stats["duplicates"].to_i
    gap_skipped_count = campaign.stats["gap_skipped"].to_i
    errors = Array(campaign.stats["errors"])
    sent_before = sent_count
    # Nil when it isn't spread, or there's no limit.
    left_today = campaign.stats["left_today"]
    # Loads them too, so the whole run uses these versions.
    made_of = campaign.made_of
    # A worker thread that is replaced while the app runs on leaves this set
    # for good. Handing over again and again would mail nobody.
    ignore_stopping = queue_adapter.stopping?
    gap = MarketingSendGap.new(campaign.team)

    # One address, one send. A person can exist as multiple subscriber rows
    # (the sync keys on external_id, not email, so duplicate source records
    # become duplicate rows sharing an address). De-dupe by normalized email
    # across the whole send so nobody is emailed twice. find_in_batches yields
    # in ascending id order, so the oldest row for an address wins.
    #
    # On a resume, addresses already sent to by an earlier run count as seen,
    # so a second subscriber row sharing one of them is skipped too.
    seen_emails = Set.new
    Subscriber.where(id: campaign.deliveries.select(:subscriber_id)).find_each do |subscriber|
      seen_emails << subscriber.email.to_s.strip.downcase
    end

    each_recipient_batch(campaign) do |batch|
      unique_batch = []
      part_full = false
      result = nil
      batch.each do |subscriber|
        key = subscriber.email.to_s.strip.downcase
        next if key.blank?
        if seen_emails.include?(key)
          duplicate_count += 1
        elsif unique_batch.size == left_today
          break part_full = true
        else
          seen_emails << key
          unique_batch << subscriber
        end
      end

      if unique_batch.any?
        claim = database { gap.claim(unique_batch.map(&:id), campaign: campaign) }
        sendable, too_soon = unique_batch.partition { |subscriber| claim.claimed?(subscriber.id) }
        gap_skipped_count += record_gap_skips(campaign, too_soon)

        result = begin
          SesSender.send_bulk(campaign: campaign, subscribers: sendable, stopping: -> { !ignore_stopping && queue_adapter.stopping? })
        rescue
          # Give back the slot of everyone this batch never reached, or the
          # resume would skip them as emailed too recently.
          reached = campaign.deliveries.where(subscriber_id: sendable.map(&:id))
            .where.not(status: "preparing").pluck(:subscriber_id)
          gap.release(claim, sendable.map(&:id) - reached)
          raise
        end
        sent_count += result.message_ids.size
        failed_count += result.failed.size
        suppressed_count += result.suppressed.size
        duplicate_count += Array(result.already_delivered).size
        left_today = [left_today - result.message_ids.size - result.unconfirmed.size, 0].max if left_today
        errors.concat(result.failed.map { |f| "#{f[:subscriber]&.email}: #{f[:error]}" })

        database { bump_last_contacted!(sendable, result) }
        database { gap.release(claim, not_sent_ids(result)) }
        database { gap.release(claim, Array(result.already_delivered).map(&:id), already_delivered: true) }
      end

      day_over = campaign.spread_over_days? && result&.daily_limit
      refusal = result&.refusal unless day_over

      stats = campaign.stats.dup
      stats["left_today"] = left_today if left_today
      stats["sent"] = sent_count
      stats["failed"] = failed_count
      stats["suppressed"] = suppressed_count
      stats["duplicates"] = duplicate_count
      stats["gap_skipped"] = gap_skipped_count
      stats["errors"] = errors
      stats["blocked_reason"] = refusal if refusal
      unless still_ours(campaign) { campaign.update_column(:stats, stats) }
        Rails.logger.warn("[SendCampaignJob] Campaign #{campaign.id} was taken over by another run; stopping.")
        return
      end
      if refusal
        return stop_for_now(campaign, retry_later: result.retry_later, progress: sent_count > sent_before, made_of: made_of)
      end
      return hand_over(campaign) if result&.interrupted
      if day_over || part_full
        return stop_for_now(campaign, next_part: true, progress: sent_count > sent_before, made_of: made_of)
      end
    end

    finish(campaign)
  rescue Segment::InvalidPredicate => e
    Rails.logger.error("[SendCampaignJob] #{e.message}")
    still_ours(campaign) { record_failure(campaign, e.message) }
  rescue => e
    Rails.logger.error("[SendCampaignJob] Failed to send campaign #{campaign.id}: #{e.class}: #{e.message}")
    Rails.logger.error(e.backtrace.first(10).join("\n")) if e.backtrace
    if e.is_a?(ActiveRecord::StatementTimeout) && made_of
      # Busy, not broken. The error still goes up, so somebody hears of it.
      campaign.stats = campaign.stats.merge("blocked_reason" => SesSender::NOT_RECORDED)
      stop_for_now(campaign, retry_later: true, progress: sent_count > sent_before, made_of: made_of)
    else
      ours(campaign).update_all(status: "failed")
    end
    raise
  end

  def ours(campaign) = Campaign.where(id: campaign.id, status: "sending", sending_job_id: run)

  # Runs the block unless another run has the campaign by now. The check and
  # the write share a transaction, so a takeover can't come in between.
  def still_ours(campaign)
    database do
      Campaign.transaction do
        next false unless Campaign.uncached { ours(campaign).exists? }
        yield
        true
      end
    end
  end

  # A Delivery can still say "sending" when SES took the email and the message
  # id couldn't be saved. Without the id SES's events never find it, so all we
  # know is that it may have arrived. A row still "preparing" belongs to a
  # stalled run that woke up and hasn't sent it yet: removing it would make
  # that run skip the person.
  def finish(campaign)
    stats = campaign.stats
    still_ours(campaign) do
      settled = campaign.deliveries.where(status: "sending").settle_interrupted!
      # A run that overlapped with this one mailed people it didn't count.
      counts = recovered_counts(campaign, settled: settled).slice("sent", "failed")
      campaign.update!(status: "sent", sent_at: Time.current, stats: stats.except("left_today").merge(counts))
    end
  end

  def stop_for_now(campaign, **options)
    still_ours(campaign) { carry_on_later(campaign, **options) }
  end

  # Fails the send, to carry on by itself if retry_later, or to send the next
  # part, which isn't a failed try. Call it in a
  # transaction: the template, sender and segment are compared in the one that
  # writes, so an edit is either seen here or clears resume_at right after.
  def carry_on_later(campaign, progress:, made_of:, retry_later: false, next_part: false)
    stats = campaign.stats
    tries = (progress || next_part) ? 0 : stats["automatic_resumes"].to_i
    wait = RESUME_WAITS[tries] if retry_later
    wait = progress ? NEXT_PART : LOOK_AGAIN if next_part
    if wait && Campaign.uncached { Campaign.find(campaign.id).made_of } != made_of
      wait = nil
      stats = stats.merge("blocked_reason" => [stats["blocked_reason"], CHANGED].compact.join(" "))
    end
    campaign.update_columns(status: "failed", resume_at: wait&.from_now, updated_at: Time.current,
      stats: stats.merge("automatic_resumes" => tries + ((wait && !next_part) ? 1 : 0)))
  end

  def database(&) = SesSender.with_database_retries(&)

  # Row lock so overlapping scheduler ticks, a manual Send and a Resume
  # can't all start the same campaign. Every path re-checks the audience
  # confirmation here, so a segment removed while the job waited in the
  # queue can't turn it into a send to the whole list. A resume also stamps updated_at,
  # which keeps a second resume out until this run goes quiet again.
  def claim_campaign(campaign, resume:, from_scheduler:)
    campaign.with_lock do
      next false unless claimable?(campaign, resume: resume, from_scheduler: from_scheduler)
      # One that was cut off halfway never gave up its place.
      unless cut_off?(campaign) || campaign.room_to_send?
        wait_for_room(campaign, resume: resume) unless from_scheduler
        next false
      end

      # One that is sending keeps going until Amazon says no. One that stopped
      # and doesn't fit any more waits for a person, who can spread the rest.
      unless campaign.sending? || campaign.spread_over_days? || (problem = campaign.daily_limit_problem).nil?
        refuse_send(campaign, problem, resume: resume, from_scheduler: from_scheduler)
        next false
      end

      by_itself = campaign.sending? && from_scheduler
      tries = (by_itself && !cut_off?(campaign)) ? tries_without_progress(campaign) : {}
      if by_itself && (reason = reason_to_wait(campaign, tries))
        wait_for_person(campaign, reason)
        next false
      end

      # Nothing of an earlier run is alive: it either failed, has been quiet
      # for Campaign::STUCK_SENDING_AFTER, or was this job's own. A failed campaign can also have been
      # put back to draft, so a fresh send can find rows too.
      unconfirmed = campaign.deliveries.in_progress.settle_interrupted!
      campaign.stats = campaign.stats.except("left_today").merge(todays_part(campaign))
      if resume
        campaign.update!(status: "sending", sending_job_id: run, sending_version: campaign.made_of_version, resume_at: nil, updated_at: Time.current,
          stats: campaign.stats.except("blocked_reason").merge(recovered_counts(campaign, settled: unconfirmed), tries))
      else
        campaign.update!(status: "sending", sending_job_id: run, sending_version: campaign.made_of_version, resume_at: nil, stats: campaign.stats.except("blocked_reason", "automatic_resumes", "handled_at_resume").merge("sent" => 0, "failed" => unconfirmed, "suppressed" => 0, "duplicates" => 0, "gap_skipped" => 0, "errors" => []))
      end
      true
    end
  end

  def todays_part(campaign)
    return {} unless campaign.spread_over_days?
    {"left_today" => Ses::DailyLimit.for(campaign)&.part(campaign.remaining_recipient_count.to_i)}.compact
  end

  # ScheduledCampaignDispatchJob asks again every minute until there is room.
  def wait_for_room(campaign, resume:)
    return campaign.update_columns(status: "failed", resume_at: Time.current, updated_at: Time.current) if resume
    # Pressing Send again doesn't put it at the back of the line.
    campaign.update!(status: "scheduled", scheduled_for: Time.current) unless campaign.send_due?
  end

  def claimable?(campaign, resume:, from_scheduler:)
    return false unless campaign.audience_confirmed?
    return quiet?(campaign) if cut_off?(campaign)
    return campaign.resumable? && (!from_scheduler || campaign.resume_due? || campaign.abandoned?) if resume

    from_scheduler ? scheduler_sendable?(campaign) : campaign.sendable?
  end

  # An email that brings down its worker would do so again on every try. If it
  # does while SES has it, that person becomes "not confirmed", which is no
  # progress either.
  def tries_without_progress(campaign)
    handled = campaign.deliveries.where.not(status: %w[preparing sending]).where("failure_kind IS NOT 'unknown'").count
    earlier = (handled > campaign.stats["handled_at_resume"].to_i) ? 0 : campaign.stats["automatic_resumes"].to_i
    {"automatic_resumes" => earlier + 1, "handled_at_resume" => handled}
  end

  # Why a send that was cut off can't carry on without a person.
  def reason_to_wait(campaign, tries = {})
    # It was already going before the app kept track of this.
    return CUT_OFF if campaign.sending_version.nil?
    return CHANGED if campaign.sending_version != campaign.made_of_version
    KEEPS_STOPPING if tries["automatic_resumes"].to_i > RESUME_WAITS.size
  end

  def wait_for_person(campaign, reason)
    campaign.update_columns(status: "failed", resume_at: nil, updated_at: Time.current,
      stats: campaign.stats.merge("blocked_reason" => reason))
  end

  # Nobody has been mailed by this run, so the campaign goes back to a state
  # its author can edit and send again.
  def refuse_send(campaign, problem, resume:, from_scheduler:)
    Rails.logger.warn("[SendCampaignJob] Campaign #{campaign.id} not sent: #{problem}")
    if resume && from_scheduler && problem == CampaignSendCheck::COMPILER_DOWN
      made_of = campaign.made_of
      return campaign.with_lock do
        next unless claimable?(campaign, resume: resume, from_scheduler: from_scheduler)

        # From here on it's "failed", and nothing asks this again.
        reason = reason_to_wait(campaign) if campaign.sending?
        next wait_for_person(campaign, reason) if reason

        campaign.stats = campaign.stats.merge("blocked_reason" => problem)
        carry_on_later(campaign, retry_later: true, progress: false, made_of: made_of)
      end
    end
    return campaign.block_resume!(problem) if resume

    campaign.with_lock do
      next unless claimable?(campaign, resume: resume, from_scheduler: from_scheduler)

      due_at = campaign.scheduled_for if campaign.scheduled?
      # No validation: something it needs can be missing since it was scheduled,
      # and it would stay scheduled and be tried again every minute.
      campaign.assign_attributes(status: "draft", scheduled_for: nil, unscheduled_reason: problem)
      campaign.save!(validate: false)
      campaign.tell_admins_not_sent(due_at) if due_at
    end
  rescue ActiveRecord::RecordInvalid => e
    Rails.logger.error("[SendCampaignJob] Couldn't record why campaign #{campaign.id} wasn't sent: #{e.message}")
  end

  # A batch writes its Delivery rows before its counts, so an interrupted run
  # can leave the counts behind, and a resume never visits those subscribers
  # again. Raise each count to what the rows show. Never lower one: deleting
  # a subscriber deletes their rows. `sent` needs a message id, so a row
  # claimed but never confirmed by SES isn't counted as sent. If that run left
  # any of those, it may have counted them as sent, so then the rows decide.
  def recovered_counts(campaign, settled:)
    rows = campaign.deliveries
    counted = settled.zero? ? campaign.stats : campaign.stats.except("sent", "failed")
    {
      "sent" => rows.sent,
      "failed" => rows.failed,
      "suppressed" => rows.where(status: "suppressed"),
      "gap_skipped" => rows.skipped
    }.to_h { |key, scope| [key, [counted[key].to_i, scope.count].max] }
      # These have no row, so a resume finds and counts them all again.
      .merge("duplicates" => 0)
  end

  # Jobs enqueued by ScheduledCampaignDispatchJob carry scheduling intent;
  # re-check it under the claim lock so a stale queue entry can't send early
  # or after the user cancelled or postponed.
  def scheduler_sendable?(campaign) = campaign.send_due?

  # The campaign's audience minus anyone who already has a Delivery for it.
  # Predicate validation lives on Segment#applies_to.
  def each_recipient_batch(campaign)
    reading_audience = true
    campaign.unsent_audience.find_in_batches(batch_size: BATCH_SIZE) do |batch|
      reading_audience = false
      yield batch
      reading_audience = true
    end
  rescue ActiveRecord::StatementInvalid => e
    # Only SQL errors from reading a segmented audience can be predicate
    # failures. Lock timeouts, I/O errors and batch writes must propagate.
    raise unless reading_audience && campaign.segment_id && e.cause.is_a?(SQLite3::SQLException)

    raise Segment::InvalidPredicate, "Predicate failed in DB: #{e.message.lines.first.chomp}"
  end

  def record_failure(campaign, message)
    stats = campaign.stats.dup
    stats["errors"] = (stats["errors"] || []) + [message]
    campaign.update!(status: "failed", stats: stats)
  end

  # A "skipped" Delivery per subscriber inside the gap. Returns how many
  # were recorded; one that already has a row was handled by another run.
  def record_gap_skips(campaign, subscribers)
    subscribers.count do |subscriber|
      database do
        Delivery.create!(campaign: campaign, subscriber: subscriber, status: "skipped",
          error_message: "inside the team's marketing send gap")
      end
      true
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::InvalidForeignKey
      # Another run handled them, or they were deleted a moment ago.
      false
    end
  end

  # Leaves out the people who may have been mailed: their slot stays taken.
  def not_sent_ids(result)
    (result.failed.map { |f| f[:subscriber] } - result.unconfirmed + result.suppressed + Array(result.refused)).compact.map(&:id)
  end

  # Stamp `last_contacted_at` + bump `times_contacted` for everyone in the
  # batch that SES accepted. Powers the "contacted in last N days" /
  # "never contacted" segment filters. One UPDATE per batch — cheap.
  # Test sends don't come through this job, so they don't bump the counter
  # (which is the right call — a test send isn't a real campaign contact).
  def bump_last_contacted!(batch, result)
    failed_ids = result.failed.map { |f| f[:subscriber]&.id }.compact.to_set
    # Suppressed subscribers had no actual send — don't bump their
    # contact recency, otherwise "never contacted" segments stop matching
    # someone who's been on the blocklist the whole time.
    suppressed_ids = result.suppressed.map(&:id).to_set
    already_delivered_ids = Array(result.already_delivered).map(&:id).to_set
    refused_ids = Array(result.refused).map(&:id).to_set
    skip_ids = failed_ids | suppressed_ids | already_delivered_ids | refused_ids
    succeeded_ids = batch.map(&:id).reject { |id| skip_ids.include?(id) }
    return if succeeded_ids.empty?

    Subscriber.where(id: succeeded_ids).update_all([
      "last_contacted_at = ?, times_contacted = COALESCE(times_contacted, 0) + 1",
      Time.current
    ])
  end
end
