require "test_helper"
require_relative "../../support/sequence_funnel_fixture"

class Sequences::AnalyticsTest < ActiveSupport::TestCase
  include SequenceFunnelFixture

  NOW = Time.utc(2026, 12, 4, 12)

  setup do
    @team = FactoryBot.create(:team)
    @sender = FactoryBot.create(:sender_address, team: @team, verified: true, ses_status: "verified")
    @fx = build_funnel_fixture(@team, @sender)
    @analytics = Sequences::Analytics.new(@fx.sequence, now: NOW)
  end

  test "per-step figures equal direct SQL counts" do
    @analytics.funnel.each do |row|
      expected = sql_step_counts(row[:step])
      assert_equal expected[:sent], row[:sent], "step #{row[:position]} sent"
      assert_equal expected[:delivered], row[:delivered], "step #{row[:position]} delivered"
      assert_equal expected[:opened], row[:opened], "step #{row[:position]} opened"
      assert_equal expected[:opened_machine_only], row[:machine_only], "step #{row[:position]} machine only"
      assert_equal expected[:clicked], row[:clicked], "step #{row[:position]} clicked"
      assert_equal expected[:bounced], row[:bounced], "step #{row[:position]} bounced"
      assert_equal expected[:unsubscribed], row[:unsubscribed], "step #{row[:position]} unsub"
      assert_equal expected[:skipped], row[:skipped], "step #{row[:position]} skipped"
      assert_equal expected[:waiting], row[:waiting], "step #{row[:position]} waiting"
    end
  end

  test "agrees with the legacy Sequence#step_stats everywhere they overlap" do
    legacy = @fx.sequence.step_stats
    @analytics.funnel.zip(legacy).each do |row, old|
      %i[waiting skipped sent delivered opened clicked bounced unsubscribed].each do |key|
        assert_equal old[key], row[key], "step #{row[:position]} #{key}"
      end
    end
  end

  test "state totals equal direct SQL counts" do
    assert_equal sql_state_counts(@fx.sequence), @analytics.states
    assert_equal 31, @analytics.enrolled
  end

  test "funnel arithmetic on the known shape" do
    f = @analytics.funnel
    assert_equal [28, 25, 12, 10], f.map { |r| r[:reached] }
    assert_equal [3, 0, 5, 0], f.map { |r| r[:waiting] }
    assert_equal [0, 3, 8, 2], f.map { |r| r[:left] }
    # reached[i-1] = reached[i] + waiting[i] + left[i]
    f.each_cons(2) { |a, b| assert_equal a[:reached], b[:reached] + b[:waiting] + b[:left] }
    assert_nil f[0][:from_previous]
    assert_in_delta 25.0 / 28, f[1][:from_previous], 1e-9
    # Of the 8 who left before step 3, 6 hit the goal. Goal hits are not
    # drop-off, so only the 2 who left for another reason count against it.
    assert_in_delta 12.0 / 14, f[2][:from_previous], 1e-9
    assert_equal [0, 0, 6, 0], f.map { |r| r[:goal_left] }
    assert_equal [0, 3, 2, 2], f.map { |r| r[:dropped] }
    # entry base drops people still waiting for this step or an earlier one
    assert_in_delta 28.0 / 28, f[0][:from_entry], 1e-9
    assert_in_delta 25.0 / 28, f[1][:from_entry], 1e-9
    assert_in_delta 12.0 / 23, f[2][:from_entry], 1e-9
    assert_in_delta 10.0 / 23, f[3][:from_entry], 1e-9
    assert_equal [0, 6, 0, 0], f.map { |r| r[:goal_after] }
  end

  test "exit breakdown covers every enrollment exactly once" do
    t = @analytics.exit_totals
    assert_equal({goal: 6, completed: 10, unsubscribed: 3, rule: 2, suppressed: 2, in_progress: 8}, t)
    assert_equal @analytics.enrolled, t.values.sum
    reasons = @analytics.exit_reason_rows.to_h { |r, _, n, _| [r, n] }
    assert_equal({"goal" => 6, "unsubscribed" => 3, "tag_removed" => 2, "suppressed" => 2}, reasons)
  end

  test "primary rate is the goal rate when a step exits on goal, else completion" do
    assert_equal :goal, @analytics.primary
    assert_in_delta 6.0 / 31, @analytics.primary_rate, 1e-9
    @fx.sequence.steps.update_all(action_trigger: nil, action_exit: false)
    plain = Sequences::Analytics.new(Sequence.find(@fx.sequence.id), now: NOW)
    assert_equal :completed, plain.primary
    assert_in_delta 10.0 / 31, plain.primary_rate, 1e-9
  end

  test "a goal exit on the last step with no finish wait counts as goal not tracked" do
    seq = Sequence.create!(team: @team, name: "Last step goal", status: "active", sender_address: @sender,
      trigger_type: "event", trigger_event_name: "x", goal_event_name: "y", finish_after_minutes: 0)
    SequenceStep.create!(sequence: seq, delay_minutes: 0, subject: "A", body_markdown: "Hi")
    SequenceStep.create!(sequence: seq, delay_minutes: 60, subject: "B", body_markdown: "Hi", action_trigger: "goal", action_exit: true)
    assert_equal :completed, Sequences::Analytics.new(seq, now: NOW).primary

    seq.update!(finish_after_minutes: 1440)
    assert_equal :goal, Sequences::Analytics.new(Sequence.find(seq.id), now: NOW).primary
  end

  test "the model never fires a goal exit on the last step when there is no finish wait" do
    seq = Sequence.create!(team: @team, name: "Single", status: "active", sender_address: @sender,
      trigger_type: "event", trigger_event_name: "x", goal_event_name: "y", finish_after_minutes: 0)
    step = SequenceStep.create!(sequence: seq, delay_minutes: 0, subject: "A", body_markdown: "Hi", action_trigger: "goal", action_exit: true)
    enr = seq.enrollments.create!(subscriber: FactoryBot.create(:subscriber, team: @team), state: "active", current_step: 0,
      enrolled_at: NOW, next_send_at: NOW)
    enr.await_action!(step, 0)
    enr.advance!
    assert_equal "completed", enr.reload.state
    refute enr.resolve_pending_action!
  end

  test "a goal exit on a middle step still counts as tracked" do
    assert Sequences::Analytics.goal_tracked?(@fx.sequence.steps.to_a, 0)
    refute Sequences::Analytics.goal_tracked?(@fx.sequence.steps.to_a.each { |s| s.action_exit = false }, 0)
  end

  test "weakest step is nil when the lowest rate is within two points of the next" do
    seq = Sequence.create!(team: @team, name: "Close", status: "active", sender_address: @sender,
      trigger_type: "event", trigger_event_name: "x")
    steps = 3.times.map { |i| SequenceStep.create!(sequence: seq, delay_minutes: 60, subject: "S#{i}", body_markdown: "Hi") }
    steps.zip([100, 98, 96]).each { |s, n| s.update_column(:skipped_count, n) }
    [1, 2].each do |cs|
      2.times do
        sub = FactoryBot.create(:subscriber, team: @team)
        seq.enrollments.create!(subscriber: sub, state: "exited", exit_reason: "unsubscribed", current_step: cs, enrolled_at: NOW - 30.days, exited_at: NOW - 20.days)
      end
    end

    a = Sequences::Analytics.new(Sequence.find(seq.id), now: NOW)
    assert_in_delta 98.0 / 100, a.funnel[1][:from_previous], 1e-9
    assert_in_delta 96.0 / 98, a.funnel[2][:from_previous], 1e-9
    assert_nil a.weakest_step
  end

  test "weakest step ignores goal exits in both the sample and the rate" do
    seq = Sequence.create!(team: @team, name: "Weakest", status: "active", sender_address: @sender,
      trigger_type: "event", trigger_event_name: "x", goal_event_name: "y")
    steps = 3.times.map do |i|
      attrs = {sequence: seq, delay_minutes: 60, subject: "S#{i}", body_markdown: "Hi"}
      attrs.update(action_trigger: "goal", action_exit: true) if i.zero?
      SequenceStep.create!(attrs)
    end
    steps.zip([100, 40, 20]).each { |s, n| s.update_column(:skipped_count, n) }
    add = ->(n, reason, cs) {
      n.times do |k|
        sub = FactoryBot.create(:subscriber, team: @team)
        seq.enrollments.create!(subscriber: sub, state: "exited", exit_reason: reason, current_step: cs, enrolled_at: NOW - 30.days, exited_at: NOW - 20.days)
      end
    }
    add.call(40, "goal", 1)         # everyone leaving before step 2 hit the goal
    add.call(12, "unsubscribed", 2) # real drop-off before step 3

    a = Sequences::Analytics.new(Sequence.find(seq.id), now: NOW)
    assert_in_delta 1.0, a.funnel[1][:from_previous], 1e-9 # 40 of 40; goal hits are not drop-off
    assert_in_delta 20.0 / 32, a.funnel[2][:from_previous], 1e-9
    assert_equal 3, a.weakest_step[:position] # counting the goal exits as drop-off would have picked step 2
  end

  test "deleting a step keeps the funnel consistent" do
    @fx.steps[0].destroy!
    a = Sequences::Analytics.new(Sequence.find(@fx.sequence.id), now: NOW)
    assert a.funnel_consistent?, "residuals #{a.funnel_residuals.inspect}"
  end

  test "rows left behind by a step deletion before #178 was fixed show up as drift" do
    stale = legacy_step_deletion!(@fx)
    a = Sequences::Analytics.new(Sequence.find(@fx.sequence.id), now: NOW)
    assert stale.positive?
    refute a.funnel_consistent?
    assert a.funnel_drift_notable?
  end

  test "cohorts group by UTC Monday and mark immature and tiny cohorts" do
    rows = @analytics.cohorts
    assert_equal Sequences::Analytics::COHORT_WEEKS, rows.size
    assert_equal Date.new(2026, 11, 30), rows.last[:week] # Monday of the week of 2026-12-04
    by_week = rows.index_by { |r| r[:week].to_s }
    assert_equal [6, 10, 5, 10], %w[2026-10-05 2026-10-12 2026-10-19 2026-10-26].map { |w| by_week[w][:n] }
    assert_equal [0, 6, 0, 0], %w[2026-10-05 2026-10-12 2026-10-19 2026-10-26].map { |w| by_week[w][:goal] }
    assert_in_delta 0.6, by_week["2026-10-12"][:rate], 1e-9
    assert_equal 31, rows.sum { |r| r[:n] }
    # Maturity = 0 + 1d + 3d + 7d = 11 days past the end of the week.
    assert by_week["2026-10-05"][:mature]
    quiet = rows.find { |r| r[:n].zero? }
    assert_nil quiet[:rate]
  end

  test "a cohort under the minimum has no rate" do
    sub = FactoryBot.create(:subscriber, team: @team)
    @fx.sequence.enrollments.create!(subscriber: sub, state: "completed", current_step: 4, enrolled_at: Time.utc(2026, 11, 30, 9), completed_at: Time.utc(2026, 12, 1))
    recent = Sequences::Analytics.new(@fx.sequence, now: NOW).cohorts.last
    assert_equal 1, recent[:n]
    assert_nil recent[:rate]
    refute recent[:mature]
  end

  test "index cohorts match the detail series for any number of sequences" do
    other = @team.sequences.create!(name: "Other", trigger_type: "event", trigger_event_name: "joined")
    other.enrollments.create!(subscriber: @fx.enrollments.first.subscriber, enrolled_at: BASE, state: "completed")

    assert_empty Sequences::IndexSummary.new([], now: NOW).rows
    [[@fx.sequence], [@fx.sequence, other]].each do |sequences|
      summary = Sequences::IndexSummary.new(sequences, now: NOW)
      sequences.each do |sequence|
        detail = Sequences::Analytics.new(sequence, now: NOW)
        assert_equal detail.cohorts, summary.row(sequence).cohorts
      end
    end
  end

  test "time to goal buckets, median and p90" do
    ttg = @analytics.time_to_goal
    assert_equal 6, ttg[:n]
    assert_equal 6, ttg[:buckets].find { |b| b[:label] == "2–3 days" }[:n]
    assert_equal 6, ttg[:buckets].sum { |b| b[:n] }
    assert_in_delta 2.125, ttg[:median_days], 0.001
    assert_in_delta 2.125, ttg[:p90_days], 0.001
  end

  test "an empty sequence and a one-step sequence render sensible figures" do
    empty = Sequence.create!(team: @team, name: "Empty", trigger_type: "event", trigger_event_name: "x")
    a = Sequences::Analytics.new(empty, now: NOW)
    assert_equal [], a.funnel
    assert_equal 0, a.enrolled
    assert_nil a.primary_rate
    assert_equal 0, a.time_to_goal[:n]
    assert_equal Sequences::Analytics::COHORT_WEEKS, a.cohorts.size

    one = Sequence.create!(team: @team, name: "One", trigger_type: "event", trigger_event_name: "x", sender_address: @sender)
    SequenceStep.create!(sequence: one, subject: "Only", body_markdown: "Hi")
    row = Sequences::Analytics.new(one, now: NOW).funnel.sole
    assert_equal 0, row[:sent]
    assert_nil row[:from_previous]
    assert_nil row[:from_entry]
  end

  test "a plain-text step marks engagement not tracked and stays out of the click rate" do
    plain = SequenceStep.create!(sequence: @fx.sequence, delay_minutes: 60, subject: "Plain", body_markdown: "Hi")
    assert plain.campaign.plain_text_only?
    before = Sequences::Analytics.new(@fx.sequence, now: NOW).click_rate
    @fx.enrollments.first(3).each_with_index do |e, k|
      Delivery.create!(campaign: plain.campaign, subscriber: e.subscriber, ses_message_id: "plain-#{k}",
        status: "delivered", sent_at: NOW - 1.day, delivered_at: NOW - 1.day)
    end

    a = Sequences::Analytics.new(@fx.sequence, now: NOW)
    row = a.funnel.last
    assert_equal false, row[:engagement_tracked]
    assert_equal 3, row[:delivered]
    assert_nil row[:open_rate]
    assert_nil row[:click_rate]
    assert_equal 1, a.untracked_steps
    assert a.funnel.first(4).all? { |r| r[:engagement_tracked] }
    assert_in_delta before, a.click_rate, 1e-9, "plain-text deliveries must not dilute the click rate"
  end

  test "an HTML step with no opens reports a measured 0%" do
    template = @team.email_templates.create!(name: "T", mjml_body: "<mjml><mj-body></mj-body></mjml>")
    seq = Sequence.create!(team: @team, name: "Html", status: "active", sender_address: @sender,
      trigger_type: "event", trigger_event_name: "x")
    step = SequenceStep.create!(sequence: seq, subject: "A", body_markdown: "Hi", email_template: template)
    sub = FactoryBot.create(:subscriber, team: @team)
    Delivery.create!(campaign: step.campaign, subscriber: sub, ses_message_id: "h-1", status: "delivered",
      sent_at: NOW, delivered_at: NOW)

    a = Sequences::Analytics.new(seq, now: NOW)
    row = a.funnel.first
    assert_equal true, row[:engagement_tracked]
    assert_equal 0.0, row[:open_rate]
    assert_equal 0.0, row[:click_rate]
    assert_equal 0.0, a.click_rate
  end

  test "a sequence of only plain-text steps has no click rate" do
    seq = Sequence.create!(team: @team, name: "All plain", status: "active", sender_address: @sender,
      trigger_type: "event", trigger_event_name: "x")
    step = SequenceStep.create!(sequence: seq, subject: "A", body_markdown: "Hi")
    Delivery.create!(campaign: step.campaign, subscriber: FactoryBot.create(:subscriber, team: @team),
      ses_message_id: "p-1", status: "delivered", sent_at: NOW, delivered_at: NOW)
    assert_nil Sequences::Analytics.new(seq, now: NOW).click_rate
  end

  test "the query count does not grow with the number of steps" do
    count = ->(analytics) {
      n = 0
      sub = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, p| n += 1 unless %w[SCHEMA TRANSACTION].include?(p[:name]) || p[:cached] }
      analytics.funnel
      analytics.exit_totals
      analytics.cohorts
      analytics.time_to_goal
      ActiveSupport::Notifications.unsubscribe(sub)
      n
    }
    base = count.call(Sequences::Analytics.new(Sequence.find(@fx.sequence.id), now: NOW))
    30.times { |i| SequenceStep.create!(sequence: @fx.sequence, subject: "More #{i}", body_markdown: "Hi") }
    more = count.call(Sequences::Analytics.new(Sequence.find(@fx.sequence.id), now: NOW))
    assert_equal base, more, "queries must not depend on step count"
    assert_operator more, :<=, 12
  end
end
