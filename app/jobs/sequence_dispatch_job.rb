# Every minute (config/recurring.yml): hand each due enrollment to
# SequenceStepSendJob. The send job claims the row itself, so a double
# dispatch (overlapping ticks) can't double-send.
#
# Each AWS account gets what it can send in a minute, spread over that minute.
# The rest are still due on the next tick. So a big sequence on a slow account
# never fills the queue that everyone's sequences go through, and while a
# campaign is going out on the same account, the two share it. An account on
# hold (Ses::Pace) gets nothing until the hold is over.
class SequenceDispatchJob < ApplicationJob
  queue_as :default

  # The most one account gets, however fast it may send.
  BATCH_LIMIT = 5_000
  NO_ACCOUNT_PER_SECOND = Ses::Pace::UNKNOWN_MAX

  def perform(now: Time.current)
    due = SequenceEnrollment.due(now)
      .joins(sequence: :team)
      .where(sequences: {status: "active"}, teams: {sequences_enabled: true})

    Team.where(id: due.distinct.pluck("sequences.team_id")).includes(:ses_configuration)
      .group_by { |team| Ses::Pace.for(team) }
      .each { |pace, teams| dispatch(due, pace, teams, now) }
  end

  private

  def dispatch(due, pace, teams, now)
    RefreshSesLimitsJob.perform_later(teams.first) if pace&.due_for_check?(now)
    return if pace&.held?(now)

    per_second = pace ? pace.per_second : NO_ACCOUNT_PER_SECOND
    per_second /= 2 if campaign_sending?(pace)
    limit = (per_second * 60 / teams.size).ceil.clamp(1, BATCH_LIMIT)

    # One from each team in turn, so none waits for another's whole list.
    lists = teams.map do |team|
      due.where(sequences: {team_id: team.id}).order(:next_send_at).limit(limit).pluck(:id, :current_step)
    end
    longest = lists.map(&:size).max
    if longest.positive?
      lists.flat_map { |list| list.each_with_index.map { |row, turn| [turn, row] } }
        .sort_by(&:first).each_with_index do |(_, (id, step)), index|
          wait = (index / per_second).floor
          (wait.zero? ? SequenceStepSendJob : SequenceStepSendJob.set(wait: wait.seconds)).perform_later(id, step)
        end
    end
  end

  # Any team on the account, not only those with a sequence step due.
  def campaign_sending?(pace)
    return false if pace.nil?
    Campaign.where(status: "sending").includes(team: :ses_configuration).any? do |campaign|
      # Resumable: its worker died, so nothing is going out.
      campaign.team.ses_configuration&.pace_key == pace.account_key && !campaign.resumable?
    end
  end
end
