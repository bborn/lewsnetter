# Sends one step of one enrollment. Every check runs right before the send,
# so a subscriber who unsubscribed, got suppressed or matched the exit
# segment since the last step gets nothing more. First, though, the previous
# step's action (goal hit / link clicked) gets its turn: it can tag the
# subscriber and exit them before this step goes out.
#
# The team's marketing send gap (MarketingSendGap) comes before all of that:
# a step due too soon after the subscriber's last marketing email waits, by
# moving next_send_at to the moment the gap ends. current_step stays put, so
# the step is neither skipped nor sent twice, and the steps after it keep
# their delays, counted from when this one actually goes out. Transactional
# sequences don't wait and don't count toward the gap.
#
# The team's send window (SendWindow) works the same way: a step claimed
# outside the allowed weekdays/hours, in the recipient's time zone, goes back
# to wait for the next allowed slot without sending.
#
# One enrollment gets each step's email at most once. If it has gone out, or may
# have (SES didn't answer, or the worker died), the person moves on as if it
# had been sent, whatever failed afterwards.
#
# When SesSender refuses the email (no SES, no unsubscribe link, no postal
# address, SES turning the whole account away), the step waits and is tried again every RETRY_DELAY without using
# up an attempt, so people aren't dropped while the team fixes it. The reason
# goes on the step, and the sequence shows it. The previous step's action goes
# back to waiting too, so a click or goal in the meantime still counts.
#
# Pace: SequenceDispatchJob hands out what the AWS account can send. If a
# campaign takes the slots first, the step goes back to the next tick, so it
# doesn't keep a worker waiting. While the account is on hold (Ses::Pace: SES
# turned it away, or doesn't answer), its steps stay due and wait for the
# dispatcher to hand them out again. When the hold runs out one of them goes
# first, so that turn is taken last, by a step that nothing else keeps back.
class SequenceStepSendJob < ApplicationJob
  queue_as :sequences

  MAX_ATTEMPTS = 3
  RETRY_DELAY = 1.hour
  # A claimed row is pushed this far out so the dispatcher leaves it alone
  # while we send. Overwritten by advance!/retry below.
  CLAIM_LEASE = 15.minutes

  def perform(enrollment_id, step_index)
    now = Time.current
    # Atomic claim: only the job that moves next_send_at wins, so the same
    # step never sends twice even if the dispatcher enqueued it twice.
    claimed = SequenceEnrollment
      .where(id: enrollment_id, state: "active", current_step: step_index)
      .where("next_send_at <= ?", now)
      .update_all(next_send_at: now + CLAIM_LEASE, updated_at: now)
    return if claimed.zero?

    enrollment = SequenceEnrollment.includes(:subscriber, sequence: :team).find(enrollment_id)
    claimed_until = enrollment.next_send_at
    sequence = enrollment.sequence
    subscriber = enrollment.subscriber

    # Paused or flag flipped off between dispatch and now: put it back.
    unless sequence.live?
      enrollment.update!(next_send_at: now)
      return
    end

    step = sequence.steps[step_index]
    pace = Ses::Pace.for(sequence.team)
    return wait_for_gap!(enrollment_id, claimed_until, now) if step && pace&.crowded?

    # An earlier try got as far as SES and then something failed: the worker
    # died, or the database was busy. Its claim has run out, so clear up its
    # row and carry on from there. Someone who enrolls again gets it again.
    if step
      earlier = step.campaign.deliveries.where(subscriber_id: subscriber.id)
      earlier.in_progress.settle_interrupted!
      if (sent = earlier.may_have_arrived.where(created_at: enrollment.enrolled_at..).order(:id).last)
        tag_after_interruption(subscriber, step)
        return move_on(enrollment_id, step, claimed_until: claimed_until, at: now, sent_at: sent.created_at)
      end
    end

    # Outside the team's send window (weekend, night): hold the step until
    # the next allowed slot. Covers rows queued before the window was set.
    if step && !sequence.transactional? &&
        (window_at = SendWindow.new(sequence.team).next_allowed_at(subscriber, at: now)) > now
      return wait_for_gap!(enrollment_id, claimed_until, window_at)
    end

    gap = MarketingSendGap.new(sequence.team) unless sequence.transactional?

    # Checked before the previous step's action is resolved, so that action
    # keeps waiting for its click or goal while this step waits.
    if step && gap && (allowed_at = gap.next_allowed_at(subscriber.id, at: now))
      return wait_for_gap!(enrollment_id, claimed_until, allowed_at)
    end

    pending_action = enrollment.slice(:pending_action_step, :pending_action_since)
    return if enrollment.resolve_pending_action!(at: now)

    # These run on the finish tick too (no step left), so someone who
    # unsubscribed or got suppressed during the finish wait leaves that way
    # instead of completing.
    # The column, not Mailkick's subscribed?(list) (opt-in, so always false here).
    return enrollment.exit!("unsubscribed", at: now) unless subscriber[:subscribed]
    # Enrolled before sample people were kept out of sequences.
    return enrollment.exit!("sample", at: now) if subscriber.sample?
    if Suppression.for_team_emails(sequence.team, [subscriber.email.to_s.downcase]).any?
      return enrollment.suppress!(at: now)
    end
    if sequence.exit_segment && sequence.subscriber_in_segment?(sequence.exit_segment, subscriber)
      return enrollment.exit!("exit_segment", at: now)
    end
    return enrollment.complete!(at: now) unless step

    if step.skip_segment && sequence.subscriber_in_segment?(step.skip_segment, subscriber)
      SequenceStep.where(id: step.id).update_counters(skipped_count: 1)
      return enrollment.advance!(at: now)
    end

    # Take the gap slot right before sending. Losing it means another send
    # reached this subscriber since the check above.
    if gap
      claim = gap.claim([subscriber.id], at: now)
      unless claim.claimed?(subscriber.id)
        allowed_at = gap.next_allowed_at(subscriber.id, at: now) || now
        return wait_for_gap!(enrollment_id, claimed_until, allowed_at)
      end
    end

    send = -> { SesSender.send_bulk(campaign: step.campaign, subscribers: [subscriber]) }
    result = begin
      pace ? pace.unless_held(now, &send) : send.call
    rescue
      gap.release(claim, [subscriber.id]) if claim
      raise
    end

    # Nil: the account is on hold, and this step wasn't the one to go first.
    if result.nil? || Array(result.refused).any?
      gap.release(claim, [subscriber.id]) if claim
      # Not if a step was removed meanwhile: that moves the numbering.
      SequenceEnrollment.where(id: enrollment_id, next_send_at: claimed_until, current_step: step_index)
        .update_all(pending_action)
      return wait_for_hold!(enrollment_id, claimed_until, step, pace, now) if result.nil? || pace&.reload&.held?
      step.update_columns(sending_blocked_reason: result.refusal)
      return wait_for_gap!(enrollment_id, claimed_until, now + RETRY_DELAY)
    end
    step.update_columns(sending_blocked_reason: nil) if step.sending_blocked_reason && result.message_ids.any?

    # The email is out whatever happened to the enrollment meanwhile.
    if result.suppressed.none? && result.failed.none?
      bump_last_contacted!(subscriber, now)
      add_sent_tag!(subscriber, step.sent_tag) if step.sent_tag
    elsif claim && result.unconfirmed.none?
      gap.release(claim, [subscriber.id])
    end

    record_result(enrollment_id, step, result, claimed_until: claimed_until, at: now, pending_action: pending_action, step_index: step_index)
  end

  private

  # Sending takes a while, and the enrollment can exit, be claimed again
  # after the lease, or have a step removed under it before we get back. Only
  # move it on from what it is now, and only while the claim is still ours
  # (leaving the sequence clears next_send_at, so that ends the claim too).
  def record_result(enrollment_id, step, result, claimed_until:, at:, pending_action:, step_index:)
    return move_on(enrollment_id, step, claimed_until: claimed_until, at: at) if result.unconfirmed.any?

    move_on(enrollment_id, step, claimed_until: claimed_until, at: at) do |enrollment|
      if result.suppressed.any?
        enrollment.suppress!(at: at)
      elsif result.failed.any?
        # Not if a step was removed meanwhile: that moves the numbering.
        pending_action = {} unless enrollment.current_step == step_index
        handle_failure(enrollment, result.failed.first[:error], at, pending_action)
      end
    end
  end

  # On to the next step, unless the block returns something: then it has
  # already decided what happens to this enrollment. `sent_at` is when the email
  # went out, if that was an earlier try: a click or goal since then counts.
  def move_on(enrollment_id, step, claimed_until:, at:, sent_at: at)
    SequenceEnrollment.transaction do
      enrollment = SequenceEnrollment.lock.find_by(id: enrollment_id, next_send_at: claimed_until)
      next if enrollment.nil?

      if enrollment.sequence.steps.exclude?(step)
        # Removing the step already left current_step on the one after it.
        enrollment.current_step -= 1
        enrollment.advance!(at: at)
      elsif !(block_given? && yield(enrollment))
        enrollment.await_action!(step, enrollment.current_step, at: sent_at)
        enrollment.advance!(at: at)
      end
    end
  end

  # Puts the claimed step back to wait until `until_time`, without touching
  # current_step or attempts. Only while the claim is still ours.
  def wait_for_gap!(enrollment_id, claimed_until, until_time)
    SequenceEnrollment.where(id: enrollment_id, state: "active", next_send_at: claimed_until)
      .update_all(next_send_at: until_time, updated_at: Time.current)
  end

  # Stays due. SequenceDispatchJob hands it out again when the hold is over.
  def wait_for_hold!(enrollment_id, claimed_until, step, pace, now)
    step.update_columns(sending_blocked_reason: pace.hold_reason) if pace.hold_reason
    wait_for_gap!(enrollment_id, claimed_until, now)
  end

  # The previous step's action goes back to waiting along with the step.
  def handle_failure(enrollment, error, now, pending_action)
    attempts = enrollment.attempts + 1
    Rails.logger.warn("[SequenceStepSendJob] enrollment=#{enrollment.id} attempt=#{attempts}: #{error}")
    if attempts >= MAX_ATTEMPTS
      enrollment.update!(attempts: attempts)
      enrollment.exit!("send_failed", at: now)
    else
      enrollment.update!(attempts: attempts, next_send_at: now + RETRY_DELAY, **pending_action)
    end
    true
  end

  # The tag may be what failed, and it must not keep the person on this step.
  def tag_after_interruption(subscriber, step)
    add_sent_tag!(subscriber, step.sent_tag) if step.sent_tag
  rescue => e
    Rails.logger.error("[SequenceStepSendJob] couldn't tag subscriber=#{subscriber.id}: #{e.class}: #{e.message}")
  end

  def add_sent_tag!(subscriber, tag)
    subscriber.add_tag!(tag)
  rescue ActiveRecord::RecordNotFound => e
    # The subscriber may have been deleted while SES was sending.
    raise unless e.model == "Subscriber"
  end

  def bump_last_contacted!(subscriber, now)
    Subscriber.where(id: subscriber.id).update_all(
      ["last_contacted_at = ?, times_contacted = COALESCE(times_contacted, 0) + 1", now]
    )
  end
end
