require "test_helper"

# The team's marketing send gap as a sequence step sees it: a step that comes
# too soon after the last marketing email waits, then sends.
class MarketingSendGapSequenceTest < ActiveJob::TestCase
  setup do
    @team = create(:team, sequences_enabled: true)
    sender = @team.sender_addresses.create!(email: "hello@example.com", verified: true, ses_status: "verified")
    @sequence = @team.sequences.create!(
      name: "Welcome", status: "active", trigger_type: "event", trigger_event_name: "signed_up",
      sender_address: sender
    )
    @steps = 2.times.map do |i|
      @sequence.steps.create!(delay_minutes: 60, subject: "Step #{i}", body_markdown: "Copy #{i}#{EMAIL_FOOTER}",
        action_trigger: "click", action_tag: "clicked-#{i}")
    end
    @subscriber = @team.subscribers.create!(email: "reader@example.com", external_id: "reader")

    @original_ses = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
  end

  teardown do
    Rails.application.config.ses_client = @original_ses
  end

  test "with no gap set, a step sends right after another marketing email" do
    @subscriber.update_columns(last_marketing_sent_at: 1.minute.ago)
    enrollment = enroll(step: 0)

    run_step(enrollment)

    assert_equal 1, step_deliveries(0).count
    assert_equal 1, enrollment.reload.current_step
  end

  test "a step inside the gap waits until the gap has passed, without sending or moving on" do
    @team.update!(marketing_send_gap_hours: 48)
    last_sent = 10.hours.ago
    @subscriber.update_columns(last_marketing_sent_at: last_sent)
    enrollment = enroll(step: 0)

    run_step(enrollment)

    enrollment.reload
    assert_equal 0, step_deliveries(0).count
    assert_equal ["active", 0, 0], enrollment.values_at(:state, :current_step, :attempts)
    assert_in_delta last_sent + 48.hours, enrollment.next_send_at, 1.second
    assert_in_delta last_sent, @subscriber.reload.last_marketing_sent_at, 1.second
  end

  test "a lost claim defers even if the other sender releases before the next read" do
    @team.update!(marketing_send_gap_hours: 48)
    enrollment = enroll(step: 0)
    gap = MarketingSendGap.new(@team)
    other = MarketingSendGap.new(@team)
    claim = gap.method(:claim)
    gap.define_singleton_method(:claim) do |ids, at:|
      winner = other.claim(ids, at: at)
      result = claim.call(ids, at: at)
      other.release(winner, ids)
      result
    end

    freeze_time do
      original = MarketingSendGap.method(:new)
      MarketingSendGap.define_singleton_method(:new) { |team| gap }
      begin
        run_step(enrollment)
      ensure
        MarketingSendGap.define_singleton_method(:new, original)
      end
      assert_equal 0, step_deliveries(0).count
      assert_equal [0, 0, Time.current], enrollment.reload.values_at(:current_step, :attempts, :next_send_at)

      run_step(enrollment)
      assert_equal 1, step_deliveries(0).count
      assert_equal Time.current, @subscriber.reload.last_marketing_sent_at
    end
  end

  test "the waiting step sends once the gap has passed, then moves on to the next step" do
    @team.update!(marketing_send_gap_hours: 48)
    @subscriber.update_columns(last_marketing_sent_at: 10.hours.ago)
    enrollment = enroll(step: 0)
    run_step(enrollment)
    wait_until = enrollment.reload.next_send_at

    travel_to(wait_until + 1.minute) do
      SequenceDispatchJob.perform_now
      SequenceDispatchJob.perform_now

      enrollment.reload
      assert_equal 1, step_deliveries(0).count
      assert_equal 0, step_deliveries(1).count
      assert_equal [1, 0], enrollment.values_at(:current_step, :pending_action_step)
      assert_in_delta Time.current + 60.minutes, enrollment.next_send_at, 1.second
      assert_in_delta Time.current, @subscriber.reload.last_marketing_sent_at, 1.second
    end
  end

  test "the previous step's action stays open while the next step waits" do
    @team.update!(marketing_send_gap_hours: 48)
    @subscriber.update_columns(last_marketing_sent_at: 10.hours.ago)
    enrollment = enroll(step: 1, pending_action_step: 0, pending_action_since: 2.hours.ago)

    run_step(enrollment)

    assert_equal 0, enrollment.reload.pending_action_step
  end

  test "a sent step starts the gap for the next marketing email" do
    @team.update!(marketing_send_gap_hours: 48)
    enrollment = enroll(step: 0)

    freeze_time do
      run_step(enrollment)
      assert_equal Time.current, @subscriber.reload.last_marketing_sent_at
    end
  end

  test "a send that fails gives the gap back" do
    @team.update!(marketing_send_gap_hours: 48)
    earlier = 3.days.ago
    @subscriber.update_columns(last_marketing_sent_at: earlier)
    enrollment = enroll(step: 0)

    failing = SesSender::Result.new(message_ids: [], failed: [{subscriber: @subscriber, error: "boom"}],
      suppressed: [], delivery_write_errors: 0, already_delivered: [])
    with_send_result(failing) { run_step(enrollment) }

    assert_in_delta earlier, @subscriber.reload.last_marketing_sent_at, 1.second
    assert_equal 1, enrollment.reload.attempts
  end

  test "a send that raises gives the gap back" do
    @team.update!(marketing_send_gap_hours: 48)
    earlier = 3.days.ago
    @subscriber.update_columns(last_marketing_sent_at: earlier)
    enrollment = enroll(step: 0)

    original = SesSender.method(:send_bulk)
    SesSender.define_singleton_method(:send_bulk) { |**| raise "SES client blew up" }
    begin
      assert_raises(RuntimeError) { run_step(enrollment) }
    ensure
      SesSender.define_singleton_method(:send_bulk, original)
    end

    assert_in_delta earlier, @subscriber.reload.last_marketing_sent_at, 1.second
  end

  test "a transactional sequence sends inside the gap and leaves the gap clock alone" do
    @team.update!(marketing_send_gap_hours: 48)
    @sequence.update!(transactional: true)
    last_sent = 1.hour.ago
    @subscriber.update_columns(last_marketing_sent_at: last_sent)
    enrollment = enroll(step: 0)

    run_step(enrollment)

    assert_equal 1, step_deliveries(0).count
    assert_in_delta last_sent, @subscriber.reload.last_marketing_sent_at, 1.second
  end

  test "two sequences due for one subscriber at once: one sends, the other waits" do
    @team.update!(marketing_send_gap_hours: 48)
    other = @team.sequences.create!(name: "Other", status: "active", trigger_type: "event",
      trigger_event_name: "x", sender_address: @sequence.sender_address)
    other.steps.create!(delay_minutes: 0, subject: "Other", body_markdown: "Other#{EMAIL_FOOTER}")
    first = enroll(step: 0)
    second = other.enrollments.create!(subscriber: @subscriber, state: "active", current_step: 0,
      enrolled_at: 1.day.ago, next_send_at: 1.minute.ago)

    freeze_time do
      run_step(first)
      run_step(second)

      assert_equal 1, Delivery.where(subscriber: @subscriber).count
      assert_equal 0, second.reload.current_step
      assert_in_delta 48.hours.from_now, second.next_send_at, 1.second
    end
  end

  test "a campaign sent inside the gap makes the sequence step wait" do
    @team.update!(marketing_send_gap_hours: 48)
    mjml = "<mjml><mj-body><mj-section><mj-column><mj-text>Hi#{EMAIL_FOOTER_MJML}</mj-text></mj-column></mj-section></mj-body></mjml>"
    template = @team.email_templates.create!(name: "T", mjml_body: mjml)
    campaign = @team.campaigns.create!(subject: "News", email_template: template, body_mjml: mjml,
      sender_address: @sequence.sender_address, status: "draft", all_subscribers_confirmed: true)
    freeze_time do
      SendCampaignJob.perform_now(campaign.id)
      enrollment = enroll(step: 0)

      run_step(enrollment)

      assert_equal 0, step_deliveries(0).count
      assert_in_delta 48.hours.from_now, enrollment.reload.next_send_at, 1.second
    end
  end

  private

  def enroll(step:, **attrs)
    @sequence.enrollments.create!(subscriber: @subscriber, state: "active", current_step: step,
      enrolled_at: 1.day.ago, next_send_at: 1.minute.ago, **attrs)
  end

  def run_step(enrollment)
    SequenceStepSendJob.perform_now(enrollment.id, enrollment.current_step)
  end

  def step_deliveries(index)
    Delivery.where(subscriber: @subscriber, sequence_step: @steps[index])
  end

  def with_send_result(result)
    original = SesSender.method(:send_bulk)
    SesSender.define_singleton_method(:send_bulk) { |**| result }
    yield
  ensure
    SesSender.define_singleton_method(:send_bulk, original)
  end
end
