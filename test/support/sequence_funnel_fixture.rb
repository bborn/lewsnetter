# A known-shape sequence for the analytics tests. Every number the pages show
# can be derived by hand from this:
#
#   4 HTML steps (they use a template, so opens and clicks are tracked),
#   delays 0 / 1d / 3d / 7d, no finish wait. Goal = event "upgraded";
#   steps 2 and 3 (positions) exit on goal. Step 2 skips 4 people (counter).
#
#   group                           n   current_step  state       deliveries sent
#   completed, got every email      6   4             completed   steps 1,2,3,4
#   completed, skipped step 2       4   4             completed   steps 1,3,4
#   goal exit after step 2          6   2             exited/goal steps 1,2
#   unsubscribed before step 2      3   1             exited      step 1
#   custom exit reason after step 2 2   2             exited      steps 1,2
#   suppressed before step 4        2   3             suppressed  steps 1,2,3
#   waiting on step 3               5   2             active      steps 1,2
#   waiting on step 1 (not sent)    3   0             active      none
#
# 31 enrollments. Engagement on each delivery follows its index in the step
# (see #decorate) so each rendered figure has a different, checkable value.
module SequenceFunnelFixture
  DELAYS = [0, 1440, 4320, 10_080].freeze

  Result = Struct.new(:sequence, :steps, :enrollments)

  GROUPS = [
    {n: 6, state: "completed", cs: 4, steps: [0, 1, 2, 3], week: 0},
    {n: 4, state: "completed", cs: 4, steps: [0, 2, 3], week: 1, skipped: true},
    {n: 6, state: "exited", reason: "goal", cs: 2, steps: [0, 1], week: 1},
    {n: 3, state: "exited", reason: "unsubscribed", cs: 1, steps: [0], week: 2},
    {n: 2, state: "exited", reason: "tag_removed", cs: 2, steps: [0, 1], week: 2},
    {n: 2, state: "suppressed", reason: "suppressed", cs: 3, steps: [0, 1, 2], week: 3},
    {n: 5, state: "active", cs: 2, steps: [0, 1], week: 3},
    {n: 3, state: "active", cs: 0, steps: [], week: 3}
  ].freeze

  # Monday 2026-10-05 00:00 UTC is week 0.
  BASE = Time.utc(2026, 10, 5, 12, 0, 0)

  def build_funnel_fixture(team, sender, now: Time.utc(2026, 12, 4, 12))
    seq = Sequence.create!(team: team, name: "Fixture funnel", status: "active", sender_address: sender,
      trigger_type: "event", trigger_event_name: "signed_up", goal_event_name: "upgraded")
    template = team.email_templates.create!(name: "Fixture template",
      mjml_body: "<mjml><mj-body><mj-section><mj-column><mj-text>{{ body }}</mj-text></mj-column></mj-section></mj-body></mjml>")
    steps = DELAYS.each_with_index.map do |delay, i|
      attrs = {sequence: seq, delay_minutes: delay, subject: "Email #{i + 1}", body_markdown: "Hello", email_template: template}
      attrs.update(action_trigger: "goal", action_exit: true) if [1, 2].include?(i)
      SequenceStep.create!(attrs)
    end
    steps[1].update_column(:skipped_count, 4)

    counters = Hash.new(0)
    enrollments = []
    GROUPS.each do |g|
      g[:n].times do
        sub = Subscriber.create!(team: team, email: "fx#{enrollments.size}@example.test", external_id: "fx-#{enrollments.size}", subscribed: true)
        enrolled = BASE + g[:week].weeks + (enrollments.size % 5).hours
        attrs = {sequence: seq, subscriber: sub, state: g[:state], current_step: g[:cs], enrolled_at: enrolled,
                 exit_reason: g[:reason]}
        finished = enrolled + 5.days
        attrs[:completed_at] = finished if g[:state] == "completed"
        attrs[:exited_at] = (g[:reason] == "goal") ? enrolled + 2.days + 3.hours : finished if %w[exited suppressed].include?(g[:state])
        attrs[:next_send_at] = now + 1.day if g[:state] == "active"
        enrollments << SequenceEnrollment.create!(attrs)
        g[:steps].each do |si|
          counters[si] += 1
          decorate(steps[si], sub, counters[si], enrolled + si.days)
        end
      end
    end
    Result.new(seq, steps, enrollments)
  end

  # k is the 1-based index of this delivery within its step; the modulos give
  # every figure its own count.
  def decorate(step, sub, k, at)
    d = Delivery.new(campaign: step.campaign, subscriber: sub, ses_message_id: "fx-#{step.id}-#{k}", status: "delivered",
      sent_at: at, delivered_at: at + 5.seconds)
    if (k % 11).zero?
      d.status = "bounced"
      d.bounced_at = at + 10.seconds
      d.delivered_at = nil
    elsif (k % 13).zero?
      d.delivered_at = nil
      d.status = "sent"
    end
    d.unsubscribed_at = at + 1.hour if (k % 17).zero?
    d.save!
    return if d.bounced_at

    # Machine open on every 2nd, human open on every 3rd, human link click on
    # every 7th, honeypot-only click on every 5th, machine-only click on every 9th.
    OpenEvent.create!(delivery: d, opened_at: at + 2.seconds, automated: true, automated_reason: "apple_mpp") if (k % 2).zero?
    OpenEvent.create!(delivery: d, opened_at: at + 2.hours, automated: false) if (k % 3).zero?
    ClickEvent.create!(delivery: d, clicked_at: at + 3.hours, url: "https://example.test/a", honeypot: false, automated: false) if (k % 7).zero?
    ClickEvent.create!(delivery: d, clicked_at: at + 1.second, url: "https://example.test/hp", honeypot: true, automated: true, automated_reason: "honeypot") if (k % 5).zero?
    ClickEvent.create!(delivery: d, clicked_at: at + 2.seconds, url: "https://example.test/a", honeypot: false, automated: true, automated_reason: "scanner_user_agent") if (k % 9).zero?
    d.update_columns(opened_at: at + 2.seconds) if (k % 2).zero? || (k % 3).zero?
    d.update_columns(clicked_at: at + 3.hours, click_count: 1) if (k % 7).zero?
  end

  # Independent SQL for one step, straight against the tables. Same stat
  # definitions the old page documents (see Campaign#delivery_stats).
  def sql_step_counts(step)
    c = ActiveRecord::Base.connection
    id = step.campaign_id.to_i
    one = ->(sql) { c.select_value(sql).to_i }
    human_open = "EXISTS (SELECT 1 FROM open_events o WHERE o.delivery_id = d.id AND o.automated = 0)"
    human_click = "EXISTS (SELECT 1 FROM click_events e WHERE e.delivery_id = d.id AND e.automated = 0 AND e.honeypot = 0)"
    any_open = "EXISTS (SELECT 1 FROM open_events o WHERE o.delivery_id = d.id)"
    base = "FROM deliveries d WHERE d.campaign_id = #{id}"
    {
      sent: one.call("SELECT COUNT(*) #{base} AND d.ses_message_id IS NOT NULL"),
      delivered: one.call("SELECT COUNT(*) #{base} AND d.delivered_at IS NOT NULL"),
      opened: one.call("SELECT COUNT(*) #{base} AND (#{human_open} OR #{human_click})"),
      opened_machine_only: one.call("SELECT COUNT(*) #{base} AND #{any_open} AND NOT (#{human_open} OR #{human_click})"),
      clicked: one.call("SELECT COUNT(*) #{base} AND #{human_click}"),
      bounced: one.call("SELECT COUNT(*) #{base} AND (d.bounced_at IS NOT NULL OR d.status = 'bounced')"),
      unsubscribed: one.call("SELECT COUNT(*) #{base} AND d.unsubscribed_at IS NOT NULL"),
      skipped: one.call("SELECT skipped_count FROM sequence_steps WHERE id = #{step.id}"),
      waiting: one.call("SELECT COUNT(*) FROM sequence_enrollments WHERE sequence_id = #{step.sequence_id} AND state = 'active' AND current_step = #{step.position - 1}")
    }
  end

  def sql_state_counts(sequence)
    ActiveRecord::Base.connection.select_rows(
      "SELECT state, COUNT(*) FROM sequence_enrollments WHERE sequence_id = #{sequence.id} GROUP BY state"
    ).to_h { |s, n| [s, n.to_i] }.reverse_merge("active" => 0, "completed" => 0, "exited" => 0, "suppressed" => 0)
  end

  # Deletes the first step the way the app did before #178 was fixed: only
  # active enrollments were re-pointed, so finished rows past the deleted step
  # kept their old index. Returns how many finished rows were left stale.
  def legacy_step_deletion!(fx)
    finished = SequenceEnrollment.where(sequence_id: fx.sequence.id)
      .where.not(state: "active").where("current_step > 0").pluck(:id)
    fx.steps[0].destroy!
    SequenceEnrollment.where(id: finished).update_all("current_step = current_step + 1")
    finished.size
  end
end
