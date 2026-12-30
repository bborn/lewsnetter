require "test_helper"

# The five people a new team starts with are for trying things. No campaign or
# sequence mails them, and they aren't counted.
class SamplePeopleTest < ActiveSupport::TestCase
  setup do
    @team = create(:team, sequences_enabled: true)
    Teams::SampleDataSeeder.new(@team).send(:seed_subscribers)
    @alice = @team.subscribers.find_by!(external_id: "demo-1")
    @campaign = create(:campaign, team: @team)
  end

  def real(**attributes) = create(:subscriber, team: @team, subscribed: true, **attributes)

  test "everyone is everyone but the samples" do
    assert_equal 0, @campaign.recipient_count
    assert_equal 5, @campaign.samples_left_out.size

    # At the same domain, and one with an ID like a sample's.
    people = [real(email: "ann@example.com", external_id: nil), real(email: "bo@example.com", external_id: "demo-6")]
    assert_equal people, @campaign.audience.order(:id).to_a
    assert_equal people, @campaign.unsent_audience.order(:id).to_a

    # One who isn't subscribed was never in the number.
    @alice.update!(subscribed: false)
    assert_equal [2, 4], [@campaign.recipient_count, @campaign.samples_left_out.size]
  end

  test "a sample somebody made their own is a real person" do
    @alice.update!(email: "me@example.com")
    refute @alice.sample?
    assert_equal [@alice], @campaign.audience.to_a

    bob = @team.subscribers.find_by!(external_id: "demo-2")
    bob.update!(external_id: nil)
    refute bob.sample?
    assert_equal [@alice, bob], @campaign.audience.order(:id).to_a
  end

  test "a sample stored before emails were encrypted is still one" do
    Subscriber.where(id: @alice.id).update_all(["email = ?", "alice.demo@example.com"])
    assert_includes @team.subscribers.samples, @alice
    assert_equal 0, @campaign.recipient_count
  end

  test "a segment leaves them out too, with or without companies in it" do
    ann = real(email: "ann@example.com", external_id: nil, custom_attributes: {"plan" => "growth"})
    growth = "json_extract(subscribers.custom_attributes, '$.plan') = 'growth'"
    [growth, "#{growth} AND companies.id IS NULL"].each do |predicate|
      @campaign.update!(segment: create(:segment, team: @team, predicate: predicate))
      assert_equal [ann], @campaign.audience.to_a
      assert_equal 1, @campaign.recipient_count
      assert_equal %w[demo-1 demo-5], @campaign.samples_left_out.pluck(:external_id)
    end
  end

  test "sending mails the real people only" do
    ann = real(email: "ann@example.com", external_id: nil)
    campaign = @team.campaigns.create!(subject: "News", status: "draft", plain_text_only: true,
      body_markdown: "Hello#{EMAIL_FOOTER}", sender_address: sender)
    with_stubbed_ses do
      campaign.send_now!
      SendCampaignJob.perform_now(campaign.id)
    end
    assert_equal ["sent", [ann.id]], [campaign.reload.status, campaign.deliveries.pluck(:subscriber_id)]
  end

  test "sequences turn them away, whatever would have started them" do
    ann = real(email: "ann@example.com", external_id: nil)
    everyone = @team.segments.create!(name: "Everyone", predicate: "1 = 1")
    by_segment = sequence(trigger_type: "segment", trigger_segment: everyone)
    SegmentEnrollmentSweepJob.perform_now
    assert_equal [ann], by_segment.enrollments.map(&:subscriber)

    by_event = sequence(trigger_type: "event", trigger_event_name: "signed_up")
    assert_nil by_event.enroll!(@alice)
    assert by_event.enroll!(ann)
  end

  test "one who was already in a sequence leaves it before the next email" do
    welcome = sequence(trigger_type: "event", trigger_event_name: "signed_up")
    enrollment = welcome.enrollments.create!(subscriber: @alice, state: "active", current_step: 0,
      enrolled_at: 1.day.ago, next_send_at: 1.minute.ago)
    with_stubbed_ses { SequenceStepSendJob.perform_now(enrollment.id, 0) }
    assert_equal ["exited", "sample"], enrollment.reload.values_at(:state, :exit_reason)
    assert_empty welcome.steps.first.campaign.deliveries
  end

  private

  def sender = @sender ||= create(:sender_address, team: @team)

  def sequence(**attributes)
    @team.sequences.create!(name: "Welcome", status: "active", sender_address: sender, **attributes).tap do |sequence|
      sequence.steps.create!(delay_minutes: 0, subject: "Hello", body_markdown: "Hi#{EMAIL_FOOTER}")
    end
  end

  def with_stubbed_ses
    was = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    yield
  ensure
    Rails.application.config.ses_client = was
  end
end
