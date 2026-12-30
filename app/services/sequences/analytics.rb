module Sequences
  # Everything the sequence pages show, computed in a handful of grouped
  # queries (the number of queries does not grow with the number of steps).
  #
  # Per-step figures keep the definitions the old page used, so old and new
  # numbers agree wherever they overlap (see Campaign#delivery_stats):
  #
  #   sent         ses_message_id present
  #   delivered    delivered_at present
  #   opened       a human open event, or a human click on a real link
  #                (automated opens, e.g. Apple MPP, are excluded)
  #   clicked      a human click on a real link (honeypot and scanner clicks excluded)
  #   bounced      bounced_at present or status "bounced"
  #   unsubscribed unsubscribed_at present
  #   waiting      active enrollments whose next step is this one
  #
  # A step with no template goes out as plain text, with no open pixel and no
  # tracked links. Its row has engagement_tracked: false and nil open and
  # click rates (its zero opens and clicks mean "not measured"), and the
  # sequence click rate leaves it out.
  #
  # Funnel vocabulary. A step is "reached" by an enrollment when it was sent
  # the email or skipped it by the step's skip rule (a skip is not a drop-off).
  # Enrollments leave from `current_step`, the index of the step they were
  # due for, so "left before step i" = exited/suppressed with current_step i
  # (a goal exit after step i-1 lands on i for the same reason). That gives
  #
  #   reached[i-1]  =  reached[i] + waiting[i] + left_before[i]
  #
  # The conversion shown for step i is reached[i] / (reached[i] + dropped[i]),
  # where dropped[i] = left_before[i] minus the goal exits. Someone who hit the
  # goal got what the sequence was for, so they are counted on their own line
  # (goal_left) and left out of the rate and of weakest_step.
  # Subscribers still waiting are left out of both sides, so a freshly
  # enrolled burst does not read as a drop-off.
  #
  # SQLite specific in two places (strftime/julianday); so are prod and dev.
  class Analytics
    COHORT_WEEKS = 26
    MIN_COHORT = 5 # smaller cohorts are drawn as gaps, not rates
    MIN_GOAL_SAMPLE = 5

    # Exit categories, in the order the bar is drawn. Free-text reasons that
    # are not listed fall into :rule (the rules the sequence owner configured).
    CATEGORIES = %i[goal completed unsubscribed rule suppressed].freeze
    REASON_CATEGORY = {
      "goal" => :goal,
      "unsubscribed" => :unsubscribed,
      "suppressed" => :suppressed,
      "send_failed" => :suppressed
    }.freeze
    REASON_LABELS = {
      "goal" => "Hit the goal",
      "clicked" => "Clicked a link (step action)",
      "exit_segment" => "Matched the exit segment",
      "unsubscribed" => "Unsubscribed",
      "suppressed" => "Address suppressed",
      "send_failed" => "Send failed 3 times",
      "sample" => "Sample person, never mailed"
    }.freeze

    TTG_BUCKETS = [
      ["< 1 day", 0, 1], ["1–2 days", 1, 2], ["2–3 days", 2, 3], ["3–7 days", 3, 7],
      ["1–2 weeks", 7, 14], ["2–4 weeks", 14, 28], ["4+ weeks", 28, nil]
    ].freeze

    attr_reader :sequence, :now

    def initialize(sequence, now: Time.current)
      @sequence = sequence
      @now = now
    end

    def steps = @steps ||= sequence.steps.includes(:skip_segment, :campaign).to_a

    def enrolled = states.values.sum

    def states
      @states ||= %w[active completed exited suppressed].index_with { 0 }.merge(
        enrollment_groups.each_with_object(Hash.new(0)) { |((state, _, _), n), h| h[state] += n }
      )
    end

    # Has a step that exits people when the goal is hit? Only those hits are
    # recorded: a goal reached by someone not on such a step leaves no trace.
    # A goal exit on the last step never fires when the sequence has no finish
    # wait: the enrollment completes right after that email goes out and only
    # active enrollments are checked. That counts as not tracked.
    def goal_tracked?
      return @goal_tracked if defined?(@goal_tracked)
      @goal_tracked = self.class.goal_tracked?(steps, sequence.finish_after_minutes)
    end

    def self.goal_tracked?(steps, finish_after_minutes)
      last = steps.last
      steps.any? do |s|
        next false unless s.action_trigger == "goal" && s.action_exit
        !s.equal?(last) || finish_after_minutes.to_i.positive?
      end
    end

    # :goal when goal exits are recorded, else :completed.
    def primary = goal_tracked? ? :goal : :completed

    def primary_count = primary_counts.fetch(primary)

    def primary_rate = enrolled.zero? ? nil : primary_count.fdiv(enrolled)

    # How many enrolled people it is still too early to judge.
    def in_progress = states["active"]

    # Minutes from enrollment until the last person has had every email and
    # the finish wait: the age a cohort needs before its rate stops moving.
    def maturity_minutes = steps.sum(&:delay_minutes) + sequence.finish_after_minutes.to_i

    # --- Funnel -----------------------------------------------------------

    def funnel
      @funnel ||= build_funnel
    end

    # reached[i-1] - (reached[i] + waiting[i] + left[i]) for each step after the
    # first. All zero when the step counts reconcile. Real data can drift, for
    # two reasons. SequenceStepSendJob keeps the email that went out even if the
    # enrollment ended meanwhile (an unsubscribe during the send), so that person
    # counts as reaching step i and as leaving before it. And deleting a step
    # re-points only active enrollments, so exited and suppressed rows keep the
    # old current_step (data fix tracked in issue #178; this class only reports it).
    def funnel_residuals
      funnel.each_cons(2).map { |prev, cur| prev[:reached] - cur[:reached] - cur[:waiting] - cur[:left] }
    end

    def funnel_consistent? = funnel_residuals.all?(&:zero?)

    def funnel_drift = funnel_residuals.sum(&:abs)

    # Drift worth telling the reader about: more than one person and more than
    # 2% of those enrolled.
    def funnel_drift_notable? = funnel_drift > [1, enrolled * 0.02].max

    # The step with the lowest continue rate, once there is enough to compare:
    # at least three steps and 30 people past the wait on it. Goal exits are not
    # drop-off, so they count on neither side. It has to trail the next-lowest
    # step by WEAKEST_MARGIN, or the flag would land on a step whose rate reads
    # the same as its neighbours once rounded. Nil otherwise.
    WEAKEST_MARGIN = 0.02

    def weakest_step
      return nil if funnel.size < 3
      candidates = funnel.select { |r| r[:from_previous] && (r[:reached] + r[:dropped]) >= 30 }
      return nil if candidates.size < 2
      lowest, runner_up = candidates.min_by(2) { |r| r[:from_previous] }
      lowest if runner_up[:from_previous] - lowest[:from_previous] >= WEAKEST_MARGIN
    end

    # Click rate over every tracked email the sequence sent (human clicks /
    # delivered). Plain-text steps are left out of both sides; nil when no
    # tracked step has delivered anything.
    def click_rate
      tracked = funnel.select { |r| r[:engagement_tracked] }
      delivered = tracked.sum { |r| r[:delivered] }
      delivered.positive? ? tracked.sum { |r| r[:clicked] }.fdiv(delivered) : nil
    end

    def untracked_steps = funnel.count { |r| !r[:engagement_tracked] }

    # --- Exits ------------------------------------------------------------

    # {goal:, completed:, unsubscribed:, rule:, suppressed:, in_progress:}
    def exit_totals
      @exit_totals ||= begin
        totals = CATEGORIES.index_with { 0 }
        totals[:completed] = states["completed"]
        exit_reasons.each { |reason, n| totals[REASON_CATEGORY.fetch(reason.to_s, :rule)] += n }
        totals[:in_progress] = states["active"]
        totals
      end
    end

    # [[reason, label, count, category]], largest first; state "suppressed"
    # always reads as the suppressed reason.
    def exit_reasons
      @exit_reasons ||= enrollment_groups.each_with_object(Hash.new(0)) do |((state, reason, _), n), h|
        next unless %w[exited suppressed].include?(state)
        h[(state == "suppressed") ? "suppressed" : (reason.presence || "unknown")] += n
      end
    end

    def exit_reason_rows
      exit_reasons.map { |reason, n|
        [reason, REASON_LABELS.fetch(reason, reason.tr("_", " ").capitalize), n, REASON_CATEGORY.fetch(reason, :rule)]
      }.sort_by { |_, _, n, _| -n }
    end

    def bounced_emails = funnel.sum { |row| row[:bounced] }

    def sent_emails = funnel.sum { |row| row[:sent] }

    # --- Cohorts ----------------------------------------------------------

    # One row per week (Monday, UTC) for the last COHORT_WEEKS weeks, oldest
    # first: {week:, n:, goal:, completed:, in_progress:, rate:, mature:}.
    # `rate` is nil for a cohort under MIN_COHORT; `mature` is false while
    # members can still be mid-sequence.
    def cohorts
      @cohorts ||= self.class.cohort_series(
        cohort_rows(sequence.id), primary: primary, maturity_minutes: maturity_minutes, now: now
      )
    end

    # --- Time to goal -----------------------------------------------------

    def time_to_goal
      @time_to_goal ||= build_time_to_goal
    end

    # Shared with the index so both build weeks and rates the same way.
    def self.cohort_series(rows_by_week, primary:, maturity_minutes:, now:)
      this_monday = now.utc.to_date.beginning_of_week(:monday)
      (0...COHORT_WEEKS).map { |k| this_monday - (COHORT_WEEKS - 1 - k).weeks }.map do |monday|
        n, goal, completed, active = rows_by_week.fetch(monday.to_s, [0, 0, 0, 0])
        numerator = (primary == :goal) ? goal : completed
        # The last person enrolls at the end of the week.
        mature_at = monday.to_time(:utc) + 7.days + maturity_minutes.minutes
        {week: monday, n: n, goal: goal, completed: completed, in_progress: active,
         rate: (n >= MIN_COHORT) ? numerator.fdiv(n) : nil, mature: mature_at <= now}
      end
    end

    # Plain-text emails carry no open pixel or tracked links. The backing
    # campaign is what actually sends, so it decides; a step without one has
    # sent nothing yet and follows its template choice.
    def self.engagement_tracked?(step)
      step.campaign ? !step.campaign.plain_text_only? : step.email_template_id.present?
    end

    def self.cohort_query(sequence_id_or_ids, since:)
      ids = Array(sequence_id_or_ids).map(&:to_i)
      return [] if ids.empty?
      sequence_column = "sequence_id, " if sequence_id_or_ids.is_a?(Array)
      # Monday on or before the date (UTC); the column is stored in UTC.
      week = "date(enrolled_at, '-6 days', 'weekday 1')"
      sql = <<~SQL.squish
        SELECT #{sequence_column}#{week} AS week, COUNT(*),
          SUM(exit_reason = 'goal' AND state = 'exited'), SUM(state = 'completed'), SUM(state = 'active')
        FROM sequence_enrollments
        WHERE sequence_id IN (?) AND enrolled_at >= ?
        GROUP BY #{sequence_column}week
      SQL
      ActiveRecord::Base.connection.select_rows(
        ActiveRecord::Base.sanitize_sql_array([sql, ids, since.to_time(:utc)])
      )
    end

    private

    def enrollment_groups
      @enrollment_groups ||= sequence.enrollments.group(:state, :exit_reason, :current_step).count
    end

    def primary_counts
      {goal: exit_totals[:goal], completed: exit_totals[:completed]}
    end

    def waiting_by_step
      @waiting_by_step ||= enrollment_groups.each_with_object(Hash.new(0)) do |((state, _, step), n), h|
        h[step] += n if state == "active"
      end
    end

    # exits keyed by [step index they were due for] => {category => n}
    def left_before
      @left_before ||= enrollment_groups.each_with_object(Hash.new { |h, k| h[k] = Hash.new(0) }) do |((state, reason, step), n), h|
        next unless %w[exited suppressed].include?(state)
        category = (state == "suppressed") ? :suppressed : REASON_CATEGORY.fetch(reason.to_s, :rule)
        h[step][category] += n
      end
    end

    def delivery_stats_by_campaign
      @delivery_stats_by_campaign ||= begin
        ids = steps.filter_map(&:campaign_id)
        ids.empty? ? {} : fetch_delivery_stats(ids)
      end
    end

    # Human flags are computed once per delivery in the inner query, then
    # summed. Both EXISTS hit index_*_on_delivery_id_and_automated.
    def fetch_delivery_stats(campaign_ids)
      sql = <<~SQL.squish
        SELECT campaign_id,
          SUM(sent), SUM(delivered), SUM(bounced), SUM(unsubscribed),
          SUM(human_open OR human_click), SUM(human_click),
          SUM(any_open AND NOT (human_open OR human_click))
        FROM (
          SELECT d.campaign_id,
            d.ses_message_id IS NOT NULL AS sent,
            d.delivered_at IS NOT NULL AS delivered,
            (d.bounced_at IS NOT NULL OR d.status = 'bounced') AS bounced,
            d.unsubscribed_at IS NOT NULL AS unsubscribed,
            EXISTS (SELECT 1 FROM open_events o WHERE o.delivery_id = d.id AND o.automated = 0) AS human_open,
            EXISTS (SELECT 1 FROM click_events c WHERE c.delivery_id = d.id AND c.automated = 0 AND c.honeypot = 0) AS human_click,
            EXISTS (SELECT 1 FROM open_events o WHERE o.delivery_id = d.id) AS any_open
          FROM deliveries d
          WHERE d.campaign_id IN (?)
        ) GROUP BY campaign_id
      SQL
      rows = ActiveRecord::Base.connection.select_rows(ActiveRecord::Base.sanitize_sql_array([sql, campaign_ids.map(&:to_i)]))
      rows.to_h do |cid, sent, delivered, bounced, unsub, opened, clicked, machine|
        [cid.to_i, {sent: sent.to_i, delivered: delivered.to_i, bounced: bounced.to_i, unsubscribed: unsub.to_i,
                    opened: opened.to_i, clicked: clicked.to_i, machine_only: machine.to_i}]
      end
    end

    def build_funnel
      empty = {sent: 0, delivered: 0, bounced: 0, unsubscribed: 0, opened: 0, clicked: 0, machine_only: 0}
      total = enrolled
      waiting_through = 0
      previous_reached = nil

      steps.each_with_index.map do |step, i|
        d = delivery_stats_by_campaign.fetch(step.campaign_id, empty)
        waiting = waiting_by_step[i]
        waiting_through += waiting
        left = left_before[i]
        left_total = left.values.sum
        goal_left = left[:goal]
        dropped = left_total - goal_left
        reached = d[:sent] + step.skipped_count.to_i
        eligible = total - waiting_through # not still waiting for this step or an earlier one
        from_previous = (previous_reached && (reached + dropped).positive?) ? reached.fdiv(reached + dropped) : nil
        previous_reached = reached
        tracked = self.class.engagement_tracked?(step)
        rates = tracked && d[:delivered].positive?
        {
          step: step, index: i, position: i + 1,
          sent: d[:sent], delivered: d[:delivered], bounced: d[:bounced], unsubscribed: d[:unsubscribed],
          opened: d[:opened], clicked: d[:clicked], machine_only: d[:machine_only],
          skipped: step.skipped_count.to_i, waiting: waiting,
          reached: reached, left: left_total, left_by: left.dup,
          goal_left: goal_left, dropped: dropped,
          goal_after: left_before[i + 1][:goal] || 0,
          from_previous: from_previous,
          from_entry: eligible.positive? ? reached.fdiv(eligible) : nil,
          engagement_tracked: tracked,
          click_rate: rates ? d[:clicked].fdiv(d[:delivered]) : nil,
          open_rate: rates ? d[:opened].fdiv(d[:delivered]) : nil
        }
      end
    end

    # {week_monday_iso => [n, goal, completed, active]}
    def cohort_rows(sequence_id_or_ids)
      self.class.cohort_query(sequence_id_or_ids, since: since_monday).each_with_object({}) do |(week, n, goal, completed, active), h|
        h[week] = [n.to_i, goal.to_i, completed.to_i, active.to_i]
      end
    end

    def since_monday = now.utc.to_date.beginning_of_week(:monday) - (COHORT_WEEKS - 1).weeks

    def build_time_to_goal
      scope = sequence.enrollments.where(state: "exited", exit_reason: "goal").where.not(exited_at: nil)
      n = scope.count
      return {n: n, buckets: [], median_days: nil, p90_days: nil} if n.zero?

      hours = "((julianday(exited_at) - julianday(enrolled_at)) * 24.0)"
      cases = TTG_BUCKETS.each_with_index.map do |(_, low, high), i|
        cond = "#{hours} >= #{low * 24}"
        cond += " AND #{hours} < #{high * 24}" if high
        "SUM(CASE WHEN #{cond} THEN 1 ELSE 0 END) AS b#{i}"
      end
      row = scope.pick(Arel.sql(cases.join(", ")))
      buckets = TTG_BUCKETS.each_with_index.map { |(label, _, _), i| {label: label, n: row[i].to_i} }
      quantile = ->(q) {
        v = scope.order(Arel.sql(hours)).offset(((n - 1) * q).floor).limit(1).pick(Arel.sql(hours))
        v && (v / 24.0)
      }
      {n: n, buckets: buckets, median_days: quantile.call(0.5), p90_days: quantile.call(0.9)}
    end
  end
end
