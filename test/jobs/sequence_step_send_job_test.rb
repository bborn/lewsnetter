require "test_helper"

# What happens to an enrollment that changes while its email is being sent.
# SesSender really runs (stubbed SES); the block given to send_step! runs
# right after it, before the job records the result.
class SequenceStepSendJobTest < ActiveJob::TestCase
  setup do
    @team = create(:team, sequences_enabled: true)
    sender = @team.sender_addresses.create!(email: "hello@example.com", verified: true, ses_status: "verified")
    @sequence = @team.sequences.create!(
      name: "Welcome", status: "active", trigger_type: "event", trigger_event_name: "signed_up",
      sender_address: sender, completed_tag: "done"
    )
    @steps = 3.times.map do |i|
      @sequence.steps.create!(delay_minutes: 60, subject: "Step #{i}", body_markdown: "Copy #{i}",
        action_trigger: "click", action_tag: "clicked-#{i}", sent_tag: "sent-#{i}")
    end
    @subscriber = @team.subscribers.create!(email: "reader@example.com", external_id: "reader")

    @original_ses = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    @send_bulk = SesSender.method(:send_bulk)
  end

  teardown do
    Rails.application.config.ses_client = @original_ses
    SesSender.define_singleton_method(:send_bulk, @send_bulk)
  end

  test "an undisturbed send moves on to the next step" do
    enrollment = enroll(step: 0)

    send_step!(enrollment)

    assert_equal ["active", 1, 0], enrollment.reload.values_at(:state, :current_step, :pending_action_step)
    assert_in_delta 60.minutes.from_now, enrollment.next_send_at, 5.seconds
    assert_equal 1, @subscriber.reload.times_contacted
  end

  test "an enrollment that exits during the send stays where it exited" do
    enrollment = enroll(step: 0)

    send_step!(enrollment) { other_process(enrollment).exit!("exit_segment") }

    assert_equal ["exited", "exit_segment", 0, nil, nil],
      enrollment.reload.values_at(:state, :exit_reason, :current_step, :next_send_at, :pending_action_step)
  end

  test "an enrollment that exits during its last send isn't completed" do
    enrollment = enroll(step: 2)

    send_step!(enrollment) { other_process(enrollment).exit!("exit_segment") }

    assert_equal ["exited", nil], enrollment.reload.values_at(:state, :completed_at)
    assert_not_includes @subscriber.reload.tags, "done"
  end

  test "the sent email counts even when the enrollment exits during the send" do
    enrollment = enroll(step: 0)

    send_step!(enrollment) { other_process(enrollment).exit!("exit_segment") }

    @subscriber.reload
    assert_equal 1, @subscriber.times_contacted
    assert_equal ["sent-0"], @subscriber.tags
  end

  test "removing an earlier step during the send doesn't skip the next email" do
    enrollment = enroll(step: 1)

    send_step!(enrollment) { Sequence.find(@sequence.id).steps.first.destroy! }

    enrollment.reload
    assert_equal ["active", @steps[2], @steps[1]],
      [enrollment.state, remaining_steps[enrollment.current_step], remaining_steps[enrollment.pending_action_step]]
  end

  test "removing the step being sent moves on to the one after it" do
    enrollment = enroll(step: 1)

    send_step!(enrollment) { SequenceStep.find(@steps[1].id).destroy! }

    enrollment.reload
    assert_equal ["active", @steps[2], nil], [enrollment.state, remaining_steps[enrollment.current_step], enrollment.pending_action_step]
    assert_in_delta 60.minutes.from_now, enrollment.next_send_at, 5.seconds
  end

  test "removing the last step while it sends completes the enrollment" do
    enrollment = enroll(step: 2)

    send_step!(enrollment) { SequenceStep.find(@steps[2].id).destroy! }

    assert_equal "completed", enrollment.reload.state
  end

  test "a send that outlives its claim leaves the enrollment to the new claim" do
    enrollment = enroll(step: 0)

    send_step!(enrollment) do
      other_process(enrollment).update!(next_send_at: 40.minutes.from_now)
    end

    enrollment.reload
    assert_equal 0, enrollment.current_step
    assert_in_delta 40.minutes.from_now, enrollment.next_send_at, 5.seconds
  end

  test "deleting the subscriber during the send doesn't fail the job" do
    @steps[0].update!(sent_tag: nil)
    enrollment = enroll(step: 0)

    assert_nothing_raised do
      send_step!(enrollment) { Subscriber.find(@subscriber.id).destroy! }
    end
    refute SequenceEnrollment.exists?(enrollment.id)
  end

  test "a failed or suppressed send doesn't reopen or relabel an exit" do
    [
      SesSender::Result.new(message_ids: [], failed: [{subscriber: @subscriber, error: "boom"}], suppressed: [], already_delivered: []),
      SesSender::Result.new(message_ids: [], failed: [], suppressed: [@subscriber], already_delivered: [])
    ].each do |result|
      enrollment = enroll(step: 0)

      send_step!(enrollment, result: result) { other_process(enrollment).exit!("unsubscribed") }

      assert_equal ["exited", "unsubscribed", 0, nil],
        enrollment.reload.values_at(:state, :exit_reason, :attempts, :next_send_at)
      assert_nil @subscriber.reload.times_contacted.to_i.nonzero?
    end
  end

  test "a result that can't be fully recorded isn't half recorded" do
    enrollment = enroll(step: 0)
    advance = SequenceEnrollment.instance_method(:advance!)
    SequenceEnrollment.define_method(:advance!) { |**| raise "database went away" }

    assert_raises(RuntimeError) { send_step!(enrollment) }
    assert_nil enrollment.reload.pending_action_step
  ensure
    SequenceEnrollment.define_method(:advance!, advance)
  end

  test "a suppressed send ends the enrollment" do
    enrollment = enroll(step: 0)
    result = SesSender::Result.new(message_ids: [], failed: [], suppressed: [@subscriber], already_delivered: [])

    send_step!(enrollment, result: result)

    assert_equal ["suppressed", nil], enrollment.reload.values_at(:state, :next_send_at)
  end

  test "a failed send is retried an hour later" do
    enrollment = enroll(step: 0)
    result = SesSender::Result.new(message_ids: [], failed: [{subscriber: @subscriber, error: "boom"}], suppressed: [], already_delivered: [])

    send_step!(enrollment, result: result)

    assert_equal ["active", 0, 1], enrollment.reload.values_at(:state, :current_step, :attempts)
    assert_in_delta 1.hour.from_now, enrollment.next_send_at, 5.seconds
  end

  private

  def enroll(step:)
    @sequence.enrollments.create!(subscriber: @subscriber, state: "active", current_step: step,
      enrolled_at: 1.day.ago, next_send_at: 1.minute.ago)
  end

  def other_process(enrollment) = SequenceEnrollment.find(enrollment.id)

  def remaining_steps = Sequence.find(@sequence.id).steps.to_a

  def send_step!(enrollment, result: nil, &during)
    send_bulk = @send_bulk
    SesSender.define_singleton_method(:send_bulk) do |**args|
      (result || send_bulk.call(**args)).tap { during&.call }
    end
    SequenceStepSendJob.perform_now(enrollment.id, enrollment.current_step)
  end
end
