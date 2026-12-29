require "test_helper"

class ScheduledCampaignDispatchJobTest < ActiveJob::TestCase
  # The test env runs jobs inline; use the test adapter so enqueues are
  # visible and run only when we say so.
  def queue_adapter_for_test
    ActiveJob::QueueAdapters::TestAdapter.new
  end

  setup do
    @team = create(:team)
    @other_team = create(:team)
    @team.subscribers.create!(email: "a@example.com", external_id: "sched-a", subscribed: true)
  end

  # Segment-less campaigns are only dispatched when scheduled with the
  # all-subscribers confirmation, so the helper confirms by default.
  def campaign(team, status:, scheduled_for: nil, all_subscribers_confirmed: true, segment: nil, unscheduled_reason: nil)
    team.campaigns.create!(subject: "Hi", plain_text_only: true, body_markdown: "Hello#{EMAIL_FOOTER}", status: status, scheduled_for: scheduled_for,
      all_subscribers_confirmed: all_subscribers_confirmed, segment: segment, unscheduled_reason: unscheduled_reason)
  end

  test "enqueues a send for every due scheduled campaign across teams" do
    due = campaign(@team, status: "scheduled", scheduled_for: 5.minutes.ago)
    due_elsewhere = campaign(@other_team, status: "scheduled", scheduled_for: 1.minute.ago)
    campaign(@team, status: "scheduled", scheduled_for: 1.hour.from_now)
    campaign(@team, status: "draft", scheduled_for: 1.hour.ago)
    campaign(@team, status: "scheduled", scheduled_for: nil)

    ScheduledCampaignDispatchJob.perform_now

    enqueued = enqueued_jobs.select { |j| j[:job] == SendCampaignJob }.map { |j| j[:args].first }
    assert_equal [due.id, due_elsewhere.id].sort, enqueued.sort
  end

  # The app was down when scheduled_for passed: it still goes out.
  test "a campaign whose time passed long ago is still sent" do
    overdue = campaign(@team, status: "scheduled", scheduled_for: 3.days.ago)

    ScheduledCampaignDispatchJob.perform_now

    assert_enqueued_with(job: SendCampaignJob, args: [overdue.id, {from_scheduler: true}])
  end

  test "overlapping ticks send a scheduled campaign exactly once" do
    due = campaign(@team, status: "scheduled", scheduled_for: 1.minute.ago)
    due.update_columns(sender_address_id: create(:sender_address, team: @team).id)
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub

    ScheduledCampaignDispatchJob.perform_now
    ScheduledCampaignDispatchJob.perform_now
    assert_equal 2, enqueued_jobs.count { |j| j[:job] == SendCampaignJob }

    perform_enqueued_jobs

    assert_equal "sent", due.reload.status
    assert_equal 1, due.deliveries.count
  ensure
    Rails.application.config.ses_client = original
  end

  test "skips a due campaign with no segment unless all subscribers were confirmed" do
    unconfirmed = campaign(@team, status: "scheduled", scheduled_for: 1.minute.ago, all_subscribers_confirmed: false)
    segment = @team.segments.create!(name: "Everyone A", definition: {"predicate" => "email = 'a@example.com'"})
    segmented = campaign(@team, status: "scheduled", scheduled_for: 1.minute.ago, all_subscribers_confirmed: false, segment: segment)

    ScheduledCampaignDispatchJob.perform_now

    enqueued = enqueued_jobs.select { |j| j[:job] == SendCampaignJob }.map { |j| j[:args].first }
    assert_equal [segmented.id], enqueued

    unconfirmed.reload
    assert_equal "draft", unconfirmed.status
    assert_nil unconfirmed.scheduled_for
    assert_match(/without a segment/, unconfirmed.unscheduled_reason)

    # Back in draft, so later ticks leave it alone.
    assert_no_changes -> { unconfirmed.reload.updated_at } do
      ScheduledCampaignDispatchJob.perform_now
    end
  end

  test "a stale scheduler job does not send after the user postpones" do
    due = campaign(@team, status: "scheduled", scheduled_for: 1.minute.ago)

    ScheduledCampaignDispatchJob.perform_now
    assert_enqueued_with(job: SendCampaignJob, args: [due.id, {from_scheduler: true}])

    due.update!(scheduled_for: 1.day.from_now)
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    begin
      assert_no_difference -> { Delivery.count } do
        perform_enqueued_jobs
      end
    ensure
      Rails.application.config.ses_client = original
    end

    assert_equal "scheduled", due.reload.status
  end

  test "a stale scheduler job skips a campaign whose segment was removed, and the next tick unschedules it" do
    @team.subscribers.create!(email: "b@example.com", external_id: "sched-b", subscribed: true)
    segment = @team.segments.create!(name: "Only A", definition: {"predicate" => "external_id = 'sched-a'"})
    due = campaign(@team, status: "scheduled", scheduled_for: 1.minute.ago, all_subscribers_confirmed: false, segment: segment)
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub

    ScheduledCampaignDispatchJob.perform_now
    due.update_columns(segment_id: nil)
    assert_no_difference -> { Delivery.count } do
      perform_enqueued_jobs
    end

    ScheduledCampaignDispatchJob.perform_now
    due.reload
    assert_equal "draft", due.status
    assert_match(/without a segment/, due.unscheduled_reason)
  ensure
    Rails.application.config.ses_client = original
  end

  test "the unscheduled reason clears once the campaign is scheduled again" do
    c = campaign(@team, status: "draft", unscheduled_reason: "old reason")
    c.update!(status: "scheduled", scheduled_for: 1.hour.from_now, all_subscribers_confirmed: true)
    assert_nil c.reload.unscheduled_reason
  end

  test "is registered as a recurring task in development and production" do
    config = ActiveSupport::ConfigurationFile.parse(Rails.root.join("config/recurring.yml"))
    %w[development production].each do |env|
      task = config.fetch(env).fetch("scheduled_campaign_dispatch")
      assert_equal "ScheduledCampaignDispatchJob", task["class"], env
      assert_equal "every minute", task["schedule"], env
      assert config.fetch(env).key?("sequence_dispatch"), "#{env} kept sequence_dispatch"
    end
  end
end
