module Sequences
  # One row per sequence for the index: headline rate and a weekly series for
  # the sparkline. Three queries however many sequences there are (steps come
  # preloaded with the sequences).
  class IndexSummary
    Row = Struct.new(:enrolled, :in_progress, :states, :totals, :primary, :count, :rate, :cohorts, keyword_init: true)

    def initialize(sequences, now: Time.current)
      @sequences = sequences.to_a
      @now = now
    end

    def row(sequence) = rows.fetch(sequence.id)

    def rows
      @rows ||= build
    end

    private

    def build
      ids = @sequences.map(&:id)
      states = Hash.new { |h, k| h[k] = Hash.new(0) }
      totals = Hash.new { |h, k| h[k] = Analytics::CATEGORIES.index_with { 0 }.merge(in_progress: 0) }
      SequenceEnrollment.where(sequence_id: ids).group(:sequence_id, :state, :exit_reason).count.each do |(sid, state, reason), n|
        states[sid][state] += n
        case state
        when "active" then totals[sid][:in_progress] += n
        when "completed" then totals[sid][:completed] += n
        when "suppressed" then totals[sid][:suppressed] += n
        else totals[sid][Analytics::REASON_CATEGORY.fetch(reason.to_s, :rule)] += n
        end
      end
      weekly = Hash.new { |h, k| h[k] = {} }
      since = @now.utc.to_date.beginning_of_week(:monday) - (Analytics::COHORT_WEEKS - 1).weeks
      Analytics.cohort_query(ids, since: since).each do |sid, week, n, g, c, a|
        weekly[sid.to_i][week] = [n.to_i, g.to_i, c.to_i, a.to_i]
      end

      @sequences.to_h do |seq|
        st = states[seq.id]
        enrolled = st.values.sum
        primary = Analytics.goal_tracked?(seq.steps, seq.finish_after_minutes) ? :goal : :completed
        count = (primary == :goal) ? totals[seq.id][:goal] : st["completed"]
        maturity = seq.steps.sum(&:delay_minutes) + seq.finish_after_minutes.to_i
        [seq.id, Row.new(
          enrolled: enrolled, in_progress: st["active"], states: st, totals: totals[seq.id], primary: primary, count: count,
          rate: enrolled.zero? ? nil : count.fdiv(enrolled),
          cohorts: Analytics.cohort_series(weekly[seq.id], primary: primary, maturity_minutes: maturity, now: @now)
        )]
      end
    end
  end
end
