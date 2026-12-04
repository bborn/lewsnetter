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
    assert_in_delta 12.0 / 20, f[2][:from_previous], 1e-9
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
