# Every minute (config/recurring.yml): hand each due enrollment to
# SequenceStepSendJob. The send job claims the row itself, so a double
# dispatch (overlapping ticks) can't double-send.
#
# Each AWS account gets what it can send in a minute, spread over that minute.
# While a campaign is going out on the same account, the two share it. An
# account on hold (Ses::Pace) gets nothing until the hold is over.
#
# All accounts go through one queue, which starts jobs in the order they were
# added. So the tick makes one list for all of them, sorted by when each step
# should go, and no longer than what the worker can send in a minute. Small
# accounts get all they asked for first, and the big ones share what's left.
#
# What isn't handed out is still due on the next tick.
class SequenceDispatchJob < ApplicationJob
  queue_as :default

  # About what the sending worker in config/queue.yml gets through.
  WORKER_PER_MINUTE = 1_500
  NO_ACCOUNT_PER_SECOND = Ses::Pace::UNKNOWN_MAX

  # Due rows for the teams on one AWS account, the longest waiting first.
  Account = Struct.new(:rows, :per_second)

  # Steps handed out earlier that no worker has got to yet.
  def self.backlog
    return 0 unless SequenceStepSendJob.queue_adapter.is_a?(ActiveJob::QueueAdapters::SolidQueueAdapter)
    SolidQueue::Queue.new(SequenceStepSendJob.queue_name).size
  end

  def perform(now: Time.current)
    due = SequenceEnrollment.due(now)
      .joins(sequence: :team)
      .where(sequences: {status: "active"}, teams: {sequences_enabled: true})

    accounts = teams_by_pace(due).filter_map { |pace, teams| account(due, pace, teams, now) }
    hand_out(accounts, [WORKER_PER_MINUTE - self.class.backlog, accounts.size].max)
  end

  private

  def teams_by_pace(due)
    Team.where(id: due.distinct.pluck("sequences.team_id")).includes(:ses_configuration)
      .filter_map { |team| or_skip("team #{team.id}") { [team, Ses::Pace.for(team)] } }
      .group_by(&:last).transform_values { |pairs| pairs.map(&:first) }
  end

  def account(due, pace, teams, now)
    or_skip("AWS account #{pace&.account_key}") do
      next unless pace.nil? || ready?(pace, teams, now)

      per_second = pace ? pace.per_second : NO_ACCOUNT_PER_SECOND
      per_second /= 2 if pace && accounts_with_campaigns.include?(pace.account_key)
      Account.new(due_rows(due, teams, (per_second * 60).ceil.clamp(1, WORKER_PER_MINUTE)), per_second)
    end
  end

  # Has the account's limits read when they're old. Until they've been asked for
  # once, nothing goes: the account may be far slower than we'd guess. Every
  # team is asked, because one team's keys may not be allowed to ask, and teams
  # with the same keys only share a pace until each one's account is known.
  def ready?(pace, teams, now)
    never_checked = pace.checked_at.nil?
    if pace.due_for_check?(now)
      teams.each { |team| RefreshSesLimitsJob.perform_later(team) }
      return false if never_checked
    end
    !pace.held?(now)
  end

  # One from each team in turn, so none waits for another's whole list.
  def due_rows(due, teams, limit)
    teams.flat_map { |team|
      due.where(sequences: {team_id: team.id}).order(:next_send_at).limit(limit)
        .pluck(:next_send_at, :id, :current_step).each_with_index.map { |row, turn| [turn, *row] }
    }.sort.first(limit)
  end

  def hand_out(accounts, room)
    shares = split(room, accounts.map { it.rows.size })
    spare = room - shares.sum
    steps = accounts.zip(shares).flat_map do |account, share|
      # Never faster than the worker, or its steps would pile up in front of
      # everyone else's.
      per_second = [account.per_second, (share + spare) / 60.0].min
      account.rows.first(share).each_with_index.map { |(_, due_at, id, step), index| [(index / per_second).floor, due_at, id, step] }
    end
    steps.sort.each_slice(100) do |slice|
      ActiveJob.perform_all_later(slice.map { |wait, _, id, step|
        SequenceStepSendJob.new(id, step).tap { it.set(wait: wait.seconds) if wait.positive? }
      })
    end
  end

  def split(room, wanted)
    wanted.each_with_index.sort.each_with_index.each_with_object([]) do |((want, account), index), shares|
      shares[account] = [want, room / (wanted.size - index)].min
      room -= shares[account]
    end
  end

  # Of any team, not only those with a sequence step due.
  def accounts_with_campaigns = @accounts_with_campaigns ||= Campaign.being_sent.filter_map(&:ses_account_key).to_set

  # One team's trouble, like keys that can't be decrypted, stays its own.
  def or_skip(what)
    yield
  rescue => e
    Rails.logger.error("[SequenceDispatchJob] skipped #{what}: #{e.class}: #{e.message}")
    nil
  end
end
