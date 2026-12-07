require "test_helper"

class SegmentEnrollmentSweepJobTest < ActiveJob::TestCase
  setup do
    team = create(:team, sequences_enabled: true)
    sender = team.sender_addresses.create!(email: "sender@example.com", verified: true, ses_status: "verified")
    @matching = team.segments.create!(name: "Everyone", definition: {"predicate" => "1 = 1"})
    @sequence = team.sequences.create!(name: "Welcome", status: "active", trigger_type: "event",
      trigger_event_name: "signup", goal_segment: @matching, sender_address: sender)
    @step = @sequence.steps.create!(delay_minutes: 0, subject: "Hello", body_markdown: "Welcome",
      action_trigger: "goal", action_exit: true, action_tag: "converted")
    @first, @second, @third = 3.times.map do |i|
      subscriber = team.subscribers.create!(email: "reader#{i}@example.com")
      @sequence.enrollments.create!(subscriber: subscriber, state: "active", enrolled_at: 1.day.ago)
    end
  end

  test "an exit sweep preserves an enrollment completed after the batch was loaded" do
    @sequence.update!(exit_segment: @matching)
    sweep_with_interleaved_update { @second.complete! }

    assert_equal "completed", @second.reload.state
    assert_nil @second.exit_reason
    assert_equal "exit_segment", @third.reload.exit_reason
  end

  test "an action sweep respects an action advanced by another worker" do
    @sequence.steps.create!(delay_minutes: 10, subject: "Follow up", body_markdown: "Hi",
      action_trigger: "click", action_tag: "clicked")
    await_actions
    sweep_with_interleaved_update do
      @second.update!(current_step: 2, pending_action_step: 1, pending_action_since: Time.current)
    end

    assert_equal ["active", 1], @second.reload.values_at(:state, :pending_action_step)
    assert_not_includes @second.subscriber.reload.tags, "converted"
    assert_equal "goal", @third.reload.exit_reason
  end

  test "an action sweep leaves an enrollment that exited after the batch was loaded" do
    await_actions
    sweep_with_interleaved_update { @second.exit!("unsubscribed") }

    assert_equal "unsubscribed", @second.reload.exit_reason
    assert_not_includes @second.subscriber.reload.tags, "converted"
    assert_equal "goal", @third.reload.exit_reason
  end

  test "removing a pending step during the sweep drops its action" do
    @sequence.steps.create!(delay_minutes: 10, subject: "Follow up", body_markdown: "Hi",
      action_trigger: "goal", action_tag: "followed-up")
    await_actions
    sweep_with_interleaved_update { @step.destroy! }

    assert_nil @second.reload.pending_action_step
    assert_empty @second.subscriber.reload.tags
  end

  test "an action sweep continues past a subscriber deleted during the batch" do
    await_actions
    sweep_with_interleaved_update { @second.subscriber.destroy! }

    refute SequenceEnrollment.exists?(@second.id)
    assert_equal "goal", @third.reload.exit_reason
  end

  private

  def await_actions
    [@first, @second, @third].each { |enrollment| enrollment.await_action!(@step, 0) }
  end

  # Change the second row through a separate instance while the sweep works
  # on the first row from the same batch.
  def sweep_with_interleaved_update(&change)
    first_id = @first.id
    callback = ->(enrollment) { change.call if enrollment.id == first_id && enrollment.exited? }
    SequenceEnrollment.after_update(callback)
    SegmentEnrollmentSweepJob.perform_now
  ensure
    SequenceEnrollment.skip_callback(:update, :after, callback)
  end
end
