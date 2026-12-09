# Sends one step of one enrollment. Every check runs right before the send,
# so a subscriber who unsubscribed, got suppressed or matched the exit
# segment since the last step gets nothing more. First, though, the previous
# step's action (goal hit / link clicked) gets its turn: it can tag the
# subscriber and exit them before this step goes out.
class SequenceStepSendJob < ApplicationJob
  queue_as :default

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

    return if enrollment.resolve_pending_action!(at: now)

    # These run on the finish tick too (no step left), so someone who
    # unsubscribed or got suppressed during the finish wait leaves that way
    # instead of completing.
    # The column, not Mailkick's subscribed?(list) (opt-in, so always false here).
    return enrollment.exit!("unsubscribed", at: now) unless subscriber[:subscribed]
    if Suppression.for_team_emails(sequence.team, [subscriber.email.to_s.downcase]).any?
      return enrollment.suppress!(at: now)
    end
    step = sequence.steps[step_index]
    if sequence.exit_segment && sequence.subscriber_in_segment?(sequence.exit_segment, subscriber)
      return enrollment.exit!("exit_segment", at: now)
    end
    return enrollment.complete!(at: now) unless step

    if step.skip_segment && sequence.subscriber_in_segment?(step.skip_segment, subscriber)
      SequenceStep.where(id: step.id).update_counters(skipped_count: 1)
      return enrollment.advance!(at: now)
    end

    result = SesSender.send_bulk(campaign: step.campaign, subscribers: [subscriber])

    # The email is out whatever happened to the enrollment meanwhile.
    if result.suppressed.none? && result.failed.none?
      bump_last_contacted!(subscriber, now)
      add_sent_tag!(subscriber, step.sent_tag) if step.sent_tag
    end

    record_result(enrollment_id, step, result, claimed_until: claimed_until, at: now)
  end

  private

  # Sending takes a while, and the enrollment can exit, be claimed again
  # after the lease, or have a step removed under it before we get back. Only
  # move it on from what it is now, and only while the claim is still ours
  # (leaving the sequence clears next_send_at, so that ends the claim too).
  def record_result(enrollment_id, step, result, claimed_until:, at:)
    SequenceEnrollment.transaction do
      enrollment = SequenceEnrollment.lock.find_by(id: enrollment_id, next_send_at: claimed_until)
      next if enrollment.nil?

      if enrollment.sequence.steps.exclude?(step)
        # Removing the step already left current_step on the one after it.
        enrollment.current_step -= 1
        enrollment.advance!(at: at)
      elsif result.suppressed.any?
        enrollment.suppress!(at: at)
      elsif result.failed.any?
        handle_failure(enrollment, result.failed.first[:error], at)
      else
        enrollment.await_action!(step, enrollment.current_step, at: at)
        enrollment.advance!(at: at)
      end
    end
  end

  def handle_failure(enrollment, error, now)
    attempts = enrollment.attempts + 1
    Rails.logger.warn("[SequenceStepSendJob] enrollment=#{enrollment.id} attempt=#{attempts}: #{error}")
    if attempts >= MAX_ATTEMPTS
      enrollment.update!(attempts: attempts)
      enrollment.exit!("send_failed", at: now)
    else
      enrollment.update!(attempts: attempts, next_send_at: now + RETRY_DELAY)
    end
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
