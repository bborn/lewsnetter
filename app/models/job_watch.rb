# Tells someone when the background jobs stand still. Scheduled campaigns,
# sequences and sends that carry on by themselves all wait for a job that runs
# every minute, and nothing else says so when it stops.
#
# Solid Queue already replaces a worker, dispatcher or scheduler that dies, and
# Docker the whole container. It doesn't notice when one is alive but no longer
# does its work: a scheduler whose timer for one task broke, a worker whose
# threads all hang while others wait, or no worker at all. A big import that
# keeps every thread busy looks the same from here, and holds up the same jobs.
#
# The web process asks (lib/watch_jobs.rb), because the worker may be the one
# that is dead. The single row makes sure that it's reported once, whichever
# process notices, again when something else stops too, and once more when all
# of it is over.
class JobWatch < ApplicationRecord
  # Longer than a deploy leaves us without a worker.
  LATE_AFTER = 5.minutes
  EVERY_MINUTE = %w[ScheduledCampaignDispatchJob SequenceDispatchJob UnfinishedRepliesJob].freeze
  STOPPED = "Background jobs are stuck or far behind"
  RUNNING = "Background jobs are running again"

  class << self
    # `up_for`: how long this process has been up. A worker that starts
    # together with it gets the time to catch up.
    def check(up_for:)
      problems = self.problems
      return row.over! if problems.empty?
      row.report!(problems) if up_for >= LATE_AFTER
    end

    # One text for each thing that's wrong. It stays the same for as long as
    # that goes on, because `report!` compares them.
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

    # Tells a hung worker from a busy one.
    def running
      jobs = SolidQueue::Job.where(id: SolidQueue::ClaimedExecution.select(:job_id)).order(:created_at).limit(10).pluck(:class_name, :created_at)
      jobs.map { |name, created_at| "#{name} from #{created_at.utc.iso8601}" }.to_sentence.presence || "nothing"
    end

    private

    def finished_since?(time, **jobs) = SolidQueue::Job.exists?(finished_at: time.., **jobs)

    def row = find_by(id: 1) || create_or_find_by!(id: 1)
  end

  def report!(problems)
    known = problem.to_s.lines(chomp: true)
    return if (problems - known).empty?

    now = Time.current
    # Only if the row is still as we read it: another process may have been first.
    return if self.class.where(id: id, problem: problem).update_all(reported_at: reported_at || now, problem: (known | problems).join("\n"), updated_at: now).zero?
    tell(:error, STOPPED, "#{problems.to_sentence}. Running now: #{self.class.running}", incident: now)
  end

  def over!
    return if reported_at.nil? || self.class.where(id: id).where.not(reported_at: nil).update_all(reported_at: nil, problem: nil, updated_at: Time.current).zero?
    tell(:info, RUNNING, "reported at #{reported_at.iso8601}: #{problem.to_s.lines(chomp: true).to_sentence}", incident: reported_at)
  end

  private

  # `incident`: Sentry keeps messages with the same text in one issue and only
  # says so the first time. This makes each incident an issue of its own.
  def tell(level, message, details, incident:)
    Rails.logger.public_send(level, "[JobWatch] #{message}: #{details}")
    Sentry.capture_message(message, level: level, extra: {details: details}, fingerprint: ["job-watch", incident.iso8601]) if self.class.sentry?
  end
end
