require "test_helper"

# The team's send window as a sequence sees it: due times are pushed into the
# window, and a step already due outside it is held, not sent.
class SendWindowSequenceTest < ActiveJob::TestCase
  setup do
    @team = create(:team, sequences_enabled: true)
    @team.update!(send_window_enabled: true, send_window_time_zone: "America/Chicago")
    sender = @team.sender_addresses.create!(email: "hello@example.com", verified: true, ses_status: "verified")
    @sequence = @team.sequences.create!(
      name: "Welcome", status: "active", trigger_type: "event", trigger_event_name: "signed_up",
      sender_address: sender
    )
    @steps = 2.times.map do |i|
      @sequence.steps.create!(delay_minutes: 60, subject: "Step #{i}", body_markdown: "Copy #{i}#{EMAIL_FOOTER}")
    end
    @subscriber = @team.subscribers.create!(email: "reader@example.com", external_id: "reader")

    @original_ses = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
  end

  teardown { Rails.application.config.ses_client = @original_ses }

  def chicago(*args) = ActiveSupport::TimeZone["America/Chicago"].local(*args)

  def deliveries(i) = Delivery.where(subscriber: @subscriber, sequence_step: @steps[i])

  def enroll_due(at)
    @sequence.enrollments.create!(subscriber: @subscriber, state: "active", current_step: 0,
      enrolled_at: at - 1.day, next_send_at: at - 1.minute)
  end

  test "enrolling on a Sunday holds the first step to Monday 8:00 local" do
    travel_to chicago(2026, 12, 20, 14, 11) do
      enrollment = @sequence.enroll!(@subscriber)
      assert_equal chicago(2026, 12, 21, 8), enrollment.next_send_at
    end
  end

  test "enrolling inside the window keeps the plain delay" do
    travel_to chicago(2026, 12, 22, 10) do
      enrollment = @sequence.enroll!(@subscriber)
      assert_in_delta Time.current + 60.minutes, enrollment.next_send_at, 1.second
    end
  end

  test "disabled: enrolling on a Sunday changes nothing" do
    @team.update!(send_window_enabled: false)
    travel_to chicago(2026, 12, 20, 14, 11) do
      enrollment = @sequence.enroll!(@subscriber)
      assert_in_delta Time.current + 60.minutes, enrollment.next_send_at, 1.second
    end
  end

  test "advancing to the next step lands in the window" do
    travel_to chicago(2026, 12, 25, 17, 30) do # Friday evening, +60min is 18:30
      enrollment = @sequence.enrollments.create!(subscriber: @subscriber, state: "active", current_step: 0,
        enrolled_at: 1.day.ago, next_send_at: 1.minute.ago)
      enrollment.advance!
      assert_equal chicago(2026, 12, 28, 8), enrollment.reload.next_send_at
    end
  end

  test "a step already due on Sunday is held to Monday 8:00 without sending" do
    sunday = chicago(2026, 12, 20, 15, 11)
    travel_to sunday do
      enrollment = enroll_due(sunday)
      SequenceStepSendJob.perform_now(enrollment.id, 0)

      enrollment.reload
      assert_equal 0, deliveries(0).count
      assert_equal ["active", 0, 0], enrollment.values_at(:state, :current_step, :attempts)
      assert_equal chicago(2026, 12, 21, 8), enrollment.next_send_at
    end
  end

  test "the held step sends Monday morning" do
    sunday = chicago(2026, 12, 20, 15, 11)
    enrollment = nil
    travel_to(sunday) do
      enrollment = enroll_due(sunday)
      SequenceStepSendJob.perform_now(enrollment.id, 0)
    end
    travel_to chicago(2026, 12, 21, 8, 1) do
      SequenceDispatchJob.perform_now
      SequenceDispatchJob.perform_now
      assert_equal 1, deliveries(0).count
      assert_equal 1, enrollment.reload.current_step
    end
  end

  test "a step inside the window sends" do
    tuesday = chicago(2026, 12, 22, 10)
    travel_to tuesday do
      enrollment = enroll_due(tuesday)
      SequenceStepSendJob.perform_now(enrollment.id, 0)
      assert_equal 1, deliveries(0).count
      assert_equal 1, enrollment.reload.current_step
    end
  end

  test "the subscriber's zone decides" do
    # Sunday 15:11 Chicago is Monday 06:11 in Tokyo: before 8:00 there, so held to Monday 8:00 Tokyo.
    @subscriber.update!(custom_attributes: {"timezone" => "Asia/Tokyo"})
    sunday = chicago(2026, 12, 20, 15, 11)
    travel_to sunday do
      enrollment = enroll_due(sunday)
      SequenceStepSendJob.perform_now(enrollment.id, 0)
      assert_equal ActiveSupport::TimeZone["Asia/Tokyo"].local(2026, 12, 21, 8), enrollment.reload.next_send_at
    end
  end

  test "an invalid subscriber zone falls back to the team zone" do
    @subscriber.update!(custom_attributes: {"timezone" => "Not/AZone"})
    sunday = chicago(2026, 12, 20, 15, 11)
    travel_to sunday do
      enrollment = enroll_due(sunday)
      SequenceStepSendJob.perform_now(enrollment.id, 0)
      assert_equal chicago(2026, 12, 21, 8), enrollment.reload.next_send_at
    end
  end

  test "disabled: a step due on Sunday sends" do
    @team.update!(send_window_enabled: false)
    sunday = chicago(2026, 12, 20, 15, 11)
    travel_to sunday do
      enrollment = enroll_due(sunday)
      SequenceStepSendJob.perform_now(enrollment.id, 0)
      assert_equal 1, deliveries(0).count
    end
  end

  test "transactional sequences ignore the window" do
    @sequence.update!(transactional: true)
    sunday = chicago(2026, 12, 20, 15, 11)
    travel_to sunday do
      enrollment = enroll_due(sunday)
      SequenceStepSendJob.perform_now(enrollment.id, 0)
      assert_equal 1, deliveries(0).count
    end
  end
end
