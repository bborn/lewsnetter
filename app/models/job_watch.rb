# Tells someone when the background jobs stand still. Scheduled campaigns,
# sequences and sends that carry on by themselves all wait for a job that runs
# every minute, and nothing else says so when it stops.
#
# Solid Queue already replaces a worker, dispatcher or scheduler that dies, and
# Docker the whole container. It doesn't notice when one is alive but no longer
# does its work: a scheduler whose timer for one task broke, a worker whose
# threads all hang, or no worker at all.
#
# The web process asks (lib/watch_jobs.rb), because the worker may be the one
# that is dead. The single row makes sure that it's reported once, whichever
# process notices, and once more when it's over.
class JobWatch < ApplicationRecord
  # Longer than a deploy leaves us without a worker.
  LATE_AFTER = 5.minutes
  EVERY_MINUTE = %w[ScheduledCampaignDispatchJob SequenceDispatchJob].freeze
  STOPPED = "Background jobs have stopped"
  RUNNING = "Background jobs are running again"

  class << self
    # `up_for`: how long this process has been up. A worker that starts
    # together with it gets the time to catch up.
    def check(up_for:)
      problems = self.problems
      return row.over! if problems.empty?
      row.report!(problems.to_sentence) if up_for >= LATE_AFTER
    end

    def problems(late = LATE_AFTER.ago)
      not_run = EVERY_MINUTE.reject { finished_since?(late, class_name: it) }
      # A long queue that moves is only busy.
      stuck = SolidQueue::ReadyExecution.where(created_at: ..late).distinct.pluck(:queue_name)
        .reject { finished_since?(late, queue_name: it) }

      not_run.map { "#{it} hasn't finished in the last #{LATE_AFTER.inspect}" } +
        stuck.sort.map { "nothing in the queue #{it} has finished in the last #{LATE_AFTER.inspect}, and jobs are waiting" } +
        (SolidQueue::ScheduledExecution.exists?(scheduled_at: ..late) ? ["jobs that are due aren't being started"] : [])
    end

    # For the Email Sending page. With Sentry, someone has been told.
    def notice
      row = find_by(id: 1)
      row if row&.reported_at && !sentry?
    end

    def sentry? = defined?(Sentry) && Sentry.initialized?

    private

    def finished_since?(time, **jobs) = SolidQueue::Job.exists?(finished_at: time.., **jobs)

    def row = find_by(id: 1) || create_or_find_by!(id: 1)
  end

  def report!(problem)
    now = Time.current
    return if reported_at || self.class.where(id: id, reported_at: nil).update_all(reported_at: now, problem: problem, updated_at: now).zero?
    tell(:error, STOPPED, problem)
  end

  def over!
    return if reported_at.nil? || self.class.where(id: id).where.not(reported_at: nil).update_all(reported_at: nil, problem: nil, updated_at: Time.current).zero?
    tell(:info, RUNNING, "stopped at #{reported_at.iso8601}: #{problem}")
  end

  private

  def tell(level, message, details)
    Rails.logger.public_send(level, "[JobWatch] #{message}: #{details}")
    Sentry.capture_message(message, level: level, extra: {details: details}) if self.class.sentry?
  end
end
