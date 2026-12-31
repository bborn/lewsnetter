require "test_helper"
require_relative "../../support/sequence_funnel_fixture"

# The redesigned sequence pages, over the known-shape fixture in
# test/support/sequence_funnel_fixture.rb. Every number asserted here is either
# a direct SQL count or follows by hand from the fixture's header comment.
class Account::SequencesAnalyticsPageTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include SequenceFunnelFixture

  setup do
    @user = FactoryBot.create(:onboarded_user)
    sign_in @user
    @team = @user.current_team
    @team.update!(sequences_enabled: true)
    @sender = FactoryBot.create(:sender_address, team: @team, verified: true, ses_status: "verified")
    @fx = build_funnel_fixture(@team, @sender)
  end

  def digits(text) = text.delete(",").strip.to_i

  test "the legacy per-step table and state tiles still equal SQL on the new page" do
    get account_sequence_url(@fx.sequence)
    assert_response :success
    @fx.steps.each do |step|
      expected = sql_step_counts(step)
      %i[waiting sent delivered opened clicked bounced unsubscribed skipped].each do |key|
        cell = css_select("tr[data-step-position='#{step.position}'] td[data-stat='#{key}']").first
        assert_equal expected.fetch(key), digits(cell.text), "step #{step.position} #{key}"
      end
    end
    sql_state_counts(@fx.sequence).each do |state, n|
      assert_equal n, digits(css_select("[data-enrollment-state='#{state}'] .tabular-nums").first.text), state
    end
  end

  test "each path card shows reached = sent + skipped, from SQL" do
    get account_sequence_url(@fx.sequence)
    @fx.steps.each do |step|
      c = sql_step_counts(step)
      card = css_select("[data-path-step='#{step.position}']").first.text
      assert_includes card, "#{c[:sent] + c[:skipped]} reached", "step #{step.position}"
    end
  end

  test "the exit breakdown adds up to everyone enrolled" do
    get account_sequence_url(@fx.sequence)
    counts = css_select("[data-exit-category]").to_h { |tr| [tr["data-exit-category"], digits(tr.css("[data-stat='count']").text)] }
    assert_equal({"goal" => 6, "completed" => 10, "unsubscribed" => 3, "rule" => 2, "suppressed" => 2, "in_progress" => 8}, counts)
    assert_equal @fx.enrollments.size, counts.values.sum
  end

  test "cohort table covers every enrollment" do
    get account_sequence_url(@fx.sequence)
    assert_equal @fx.enrollments.size, css_select("[data-cohort-week] td[data-stat='n']").sum { |td| digits(td.text) }
  end

  test "a plain-text step shows not tracked for opens and clicks; HTML steps keep their rates" do
    plain = SequenceStep.create!(sequence: @fx.sequence, delay_minutes: 60, subject: "Plain", body_markdown: "Hi")
    Delivery.create!(campaign: plain.campaign, subscriber: @fx.enrollments.first.subscriber, ses_message_id: "plain-1",
      status: "delivered", sent_at: 1.day.ago, delivered_at: 1.day.ago)
    get account_sequence_url(@fx.sequence)
    assert_response :success

    card = css_select("[data-path-step='#{plain.position}']").first
    assert_equal %w[clicked opened], card.css("[data-untracked]").map { |n| n["data-untracked"] }.sort
    assert_equal ["not tracked"], card.css("[data-untracked]").map { |n| n.text.strip }.uniq
    assert_equal 2, css_select("tr[data-step-position='#{plain.position}'] td[data-untracked]").size
    assert_empty css_select("[data-path-step='1'] [data-untracked]")
    assert_includes css_select("[data-summary='click_rate']").first.text, "without plain-text steps"
  end

  test "a sequence of only plain-text steps shows its click rate as not tracked" do
    seq = Sequence.create!(team: @team, name: "Plain only", status: "active", sender_address: @sender,
      trigger_type: "event", trigger_event_name: "x")
    SequenceStep.create!(sequence: seq, subject: "A", body_markdown: "Hi")
    get account_sequence_url(seq)
    summary = css_select("[data-summary='click_rate']").first.text
    assert_includes summary, "not tracked"
    assert_includes summary, "every step is plain text"
  end

  test "labels say what the numbers are, and are not" do
    get account_sequence_url(@fx.sequence)
    body = response.body
    assert_includes body, "Goal rate"
    assert_includes body, "No holdout group", "goal rate must be labelled as correlation"
    assert_match(/opens and clicks by software .* are left out/i, body, "opens must say machine opens are excluded")
    assert_includes body, "bounced. A bounced person stays enrolled"
  end

  test "headline falls back to completion when no step exits on goal" do
    @fx.steps.each { |s| s.update_columns(action_exit: false) }
    get account_sequence_url(@fx.sequence)
    assert_includes response.body, "Completion rate"
    assert_includes response.body, "No step can record the goal"
  end

  test "a reconciling funnel shows no caveat, a drifted one says so" do
    get account_sequence_url(@fx.sequence)
    assert_empty css_select("[data-funnel-note]")
    assert_equal [0] * (@fx.steps.size - 1), Sequences::Analytics.new(@fx.sequence).funnel_residuals

    # Point an exit at a step it was never due for, as an unsubscribe during a send can.
    victim = @fx.sequence.enrollments.where(state: "exited").where("current_step > 0").first
    victim.update_columns(current_step: victim.current_step - 1)
    get account_sequence_url(@fx.sequence)
    assert_equal 1, css_select("[data-funnel-note='inconsistent']").size
    assert_includes css_select("[data-funnel-note]").text, "off by 2 people"
  end

  test "the gap before a step puts goal hits on their own line and out of continued" do
    get account_sequence_url(@fx.sequence)
    gap = css_select("[data-path-gap='3']").text.squish
    assert_includes gap, "continued 86%" # 12 of 14: the 6 who hit the goal are not drop-off
    assert_includes gap, "2 left before this email (2 exit rule)"
    assert_includes gap, "6 hit the goal"
    assert_includes gap, "5 still waiting"
    assert_empty css_select("[data-path-gap='2'] [data-goal-hits]")
  end

  test "deleting a step leaves no drift note" do
    @fx.steps[0].destroy!
    get account_sequence_url(@fx.sequence.id)
    assert_response :success
    assert_empty css_select("[data-funnel-note='inconsistent']")
  end

  test "rows left behind by a step deletion before #178 was fixed show the drift note" do
    legacy_step_deletion!(@fx)
    get account_sequence_url(@fx.sequence.id)
    assert_response :success
    assert_equal 1, css_select("[data-funnel-note='inconsistent']").size
    assert_includes css_select("[data-funnel-note]").text, "A step may have been removed after people left"
  end

  test "a goal on the last step with no finish wait shows the completion headline" do
    seq = Sequence.create!(team: @team, name: "Last", status: "active", sender_address: @sender, trigger_type: "event",
      trigger_event_name: "x", goal_event_name: "y", finish_after_minutes: 0)
    SequenceStep.create!(sequence: seq, delay_minutes: 0, subject: "A", body_markdown: "Hi")
    SequenceStep.create!(sequence: seq, delay_minutes: 60, subject: "B", body_markdown: "Hi", action_trigger: "goal", action_exit: true)
    get account_sequence_url(seq)
    assert_includes response.body, "Completion rate"
    assert_includes response.body, "No step can record the goal"
  end

  test "an empty sequence renders without dividing by zero" do
    seq = Sequence.create!(team: @team, name: "Empty", status: "draft", sender_address: @sender, trigger_type: "event", trigger_event_name: "x")
    SequenceStep.create!(sequence: seq, delay_minutes: 0, subject: "Only", body_markdown: "Hi")
    get account_sequence_url(seq)
    assert_response :success
    assert_includes response.body, "Nobody has enrolled yet"
    assert_equal 1, css_select("[data-path-step]").size
  end

  test "a sequence with no steps renders" do
    seq = Sequence.create!(team: @team, name: "No steps", status: "draft", sender_address: @sender, trigger_type: "event", trigger_event_name: "x")
    get account_sequence_url(seq)
    assert_response :success
  end

  test "a twenty-one step sequence renders every step" do
    seq = Sequence.create!(team: @team, name: "Long", status: "active", sender_address: @sender, trigger_type: "event", trigger_event_name: "x")
    21.times { |i| SequenceStep.create!(sequence: seq, delay_minutes: i.zero? ? 0 : 1440, subject: "Tip #{i + 1}", body_markdown: "Hi") }
    get account_sequence_url(seq)
    assert_response :success
    assert_equal 21, css_select("[data-path-step]").size
    assert_equal 20, css_select("[data-path-gap]").size
  end

  test "show page query count does not grow with the number of steps" do
    short = count_queries { get account_sequence_url(@fx.sequence) }
    long = Sequence.create!(team: @team, name: "Long", status: "active", sender_address: @sender, trigger_type: "event",
      trigger_event_name: "x", goal_event_name: "y")
    21.times { |i| SequenceStep.create!(sequence: long, delay_minutes: 1440, subject: "Tip #{i + 1}", body_markdown: "Hi") }
    sub = Subscriber.create!(team: @team, email: "q@example.test", external_id: "q-1", subscribed: true)
    SequenceEnrollment.create!(sequence: long, subscriber: sub, state: "active", current_step: 0, enrolled_at: 2.days.ago, next_send_at: 1.day.from_now)
    longer = count_queries { get account_sequence_url(long) }
    assert_operator longer, :<=, short + 2, "21 steps took #{longer} queries vs #{short} for 4"
  end

  test "index query count does not grow with the number of sequences" do
    one = count_queries { get account_team_sequences_url(@team) }
    5.times do |i|
      seq = Sequence.create!(team: @team, name: "More #{i}", status: "active", sender_address: @sender, trigger_type: "event", trigger_event_name: "x")
      2.times { |j| SequenceStep.create!(sequence: seq, delay_minutes: 60, subject: "S#{j}", body_markdown: "Hi") }
    end
    six = count_queries { get account_team_sequences_url(@team) }
    assert_operator six, :<=, one + 2, "6 sequences took #{six} queries vs #{one} for 1"
  end

  test "index rate matches the show page headline" do
    get account_team_sequences_url(@team)
    row = css_select("tr[data-sequence-row]").first
    assert_equal "19.4%", row.css("[data-stat='rate']").text.strip # 6 goal exits of 31 enrolled
  end

  test "index renders the weekly goal rate for a team with just one sequence" do
    travel_to(Time.utc(2026, 12, 4, 12)) do
      get account_team_sequences_url(@team)
      assert_select "tr[data-sequence-row]", count: 1 do
        assert_select "svg[aria-label='Goal rate by enrollment week, latest 0%']"
      end
    end
  end

  private

  def count_queries
    n = 0
    sub = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      n += 1 unless %w[SCHEMA TRANSACTION].include?(payload[:name]) || payload[:cached]
    end
    yield
    n
  ensure
    ActiveSupport::Notifications.unsubscribe(sub)
  end
end
