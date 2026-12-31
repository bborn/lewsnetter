require "test_helper"
require "support/fake_ses"

# How many campaigns go out at once, and what happens to the next one.
class CampaignRoomTest < ActionDispatch::IntegrationTest
  include FakeSes
  include ActiveJob::TestHelper

  def queue_adapter_for_test = ActiveJob::QueueAdapters::TestAdapter.new

  setup { ses }

  def going_out(team = @team, updated_at: Time.current)
    team.campaigns.create!(subject: "Busy", body_markdown: "Hi").tap { it.update_columns(status: "sending", updated_at: updated_at) }
  end

  def other_account(key = SecureRandom.hex(4))
    create(:team).tap do |team|
      team.create_ses_configuration!(encrypted_access_key_id: key, encrypted_secret_access_key: "s", region: "us-east-1", status: "verified")
    end
  end

  # What the every-minute job would do.
  def scheduler
    perform_enqueued_jobs(only: SendCampaignJob) { ScheduledCampaignDispatchJob.perform_now }
  end

  test "a third campaign on one AWS account waits, and starts by itself when one has finished" do
    busy = going_out
    c = campaign
    assert c.room_to_send?, "one other is fine"
    going_out
    post send_now_account_campaign_url(c)
    perform_enqueued_jobs(only: SendCampaignJob)
    assert_equal ["scheduled", []], [c.reload.status, @calls]

    2.times { scheduler }
    assert_equal "scheduled", c.reload.status
    get account_campaign_url(c)
    assert_select "[data-note=waiting-for-room]", /Starts when one of the campaigns going out now has finished/
    assert_select ".campaign-show-hero .badge", "Waiting"
    assert_select "form[action='#{send_now_account_campaign_path(c)}']", 0

    busy.update_columns(status: "sent")
    get account_campaign_url(c)
    assert_select "[data-note=waiting-for-room]", false
    assert_select "[data-note=starting]"
    scheduler
    assert_equal ["sent", 3], [c.reload.status, @calls.size]
  end

  test "campaigns on other accounts don't take its place until there are six in all" do
    5.times { going_out(other_account) }
    c = campaign
    assert c.room_to_send?
    going_out(create(:team))
    SendCampaignJob.perform_now(c.id)
    assert_equal ["scheduled", []], [c.reload.status, @calls]
  end

  test "teams with the same AWS account share its two places" do
    2.times { going_out(other_account("SHARED")) }
    assert campaign.room_to_send?
    assert_not other_account("SHARED").campaigns.create!(subject: "Third", body_markdown: "Hi").room_to_send?
  end

  test "a campaign whose worker died doesn't hold a place" do
    2.times { going_out(updated_at: 1.hour.ago) }
    SendCampaignJob.perform_now(campaign.id)
    assert_equal 3, @calls.size
  end

  test "a resume waits too, whoever asked for it, and an edit stops it from starting by itself" do
    busy = [going_out, going_out]
    c = campaign
    c.update_columns(status: "failed")
    post resume_send_account_campaign_url(c)
    perform_enqueued_jobs(only: SendCampaignJob)
    assert_equal ["failed", true, []], [c.reload.status, c.resume_due?, @calls]
    get account_campaign_url(c)
    assert_select "[data-note=automatic-resume]", /when one of the campaigns going out now has finished/

    # Stuck without a worker, and picked up by the scheduler.
    stuck = campaign
    stuck.update_columns(status: "sending", updated_at: 1.hour.ago, sending_version: stuck.made_of_version)
    scheduler
    assert_equal ["failed", "sending", []], [c.reload.status, stuck.reload.status, @calls]

    c.update!(subject: "Edited")
    assert_not c.resume_due?
    busy.each { it.update_columns(status: "sent") }
    scheduler
    assert_equal %w[failed sent], [c.reload.status, stuck.reload.status]
  end

  test "a campaign that a restart cut off keeps its place" do
    2.times { going_out }
    job = SendCampaignJob.new
    c = campaign
    c.update_columns(status: "sending", updated_at: 2.minutes.ago, sending_job_id: "#{job.job_id}:1", sending_version: c.made_of_version)
    job.arguments = [c.id]
    job.perform_now
    assert_equal ["sent", 3], [c.reload.status, @calls.size]
  end

  test "a waiting campaign that is edited goes back to draft instead of going out half done" do
    busy = [going_out, going_out]
    c, moved, resent = Array.new(3) { campaign }
    [c, moved, resent].each { SendCampaignJob.perform_now(it.id) }
    # The form sends the time along, without its seconds.
    patch account_campaign_url(c), params: {campaign: {subject: "Half", scheduled_for: PersonTime.new(user: @user, team: @team).input_value(c.reload.scheduled_for)}}
    assert_equal ["draft", nil, Campaign::EDITED_WHILE_WAITING], c.reload.values_at(:status, :scheduled_for, :unscheduled_reason)

    tomorrow = 1.day.from_now.change(usec: 0)
    moved.reload.update!(scheduled_for: tomorrow)
    assert_equal "scheduled", moved.reload.status, "only the time changed"

    first = resent.reload.scheduled_for
    travel 5.minutes
    SendCampaignJob.perform_now(resent.id)
    assert resent.send_now!
    assert_equal first, resent.reload.scheduled_for, "pressing Send again keeps its place"

    resent.update!(scheduled_for: 1.minute.ago)
    assert_equal "scheduled", resent.reload.status, "only the time changed"

    # It started after the page was loaded.
    stale = Campaign.find(resent.id)
    resent.update_columns(status: "sending")
    assert_not stale.update(subject: "Too late")
    assert_includes stale.errors.full_messages.to_sentence, "can't change once a campaign is sending"
    assert_equal "sending", resent.reload.status

    busy.each { it.update_columns(status: "sent") }
    scheduler
    assert_equal ["draft", "scheduled"], [c.reload.status, moved.reload.status]
    moved.update!(subject: "Tomorrow")
    assert_equal ["draft", tomorrow, Campaign::EDITED_AFTER_SCHEDULING], moved.reload.values_at(:status, :scheduled_for, :unscheduled_reason)
  end

  test "a scheduled campaign can go back to draft, until it has started" do
    c = campaign
    c.update!(status: "scheduled", scheduled_for: 1.day.from_now)
    get account_campaign_url(c)
    assert_select "form[action='#{unschedule_account_campaign_path(c)}'] button", "Unschedule"
    assert_select ".campaign-show-hero .badge", "Scheduled"
    assert_select ".campaign-show-hero__subhead", /Scheduled for/
    date = c.reload.scheduled_for
    post unschedule_account_campaign_url(c)
    assert_equal ["draft", date], c.reload.values_at(:status, :scheduled_for)
    get account_campaign_url(c)
    assert_select "form[action='#{unschedule_account_campaign_path(c)}']", 0

    c.update_columns(status: "sending")
    post unschedule_account_campaign_url(c)
    assert_equal "sending", c.reload.status
    assert_includes flash[:alert], "isn't scheduled"
  end

  test "back to draft right after Send means nobody is mailed" do
    c = campaign
    post send_now_account_campaign_url(c)
    assert c.reload.send_due?
    get account_campaign_url(c)
    assert_select "[data-note=starting]"
    assert_select ".campaign-show-hero .badge", "Starting"
    assert_select "form[action='#{unschedule_account_campaign_path(c)}'] button", "Back to draft"
    assert_select "body", {text: /Scheduled for \w{3} \d/, count: 0}
    get account_team_campaigns_url(@team)
    assert_select "tr[data-id='#{c.id}'] .badge", "Starting"
    assert_select "tr[data-id='#{c.id}']", {text: /Scheduled/, count: 0}
    get account_team_url(@team)
    assert_select "body", /Nothing scheduled/
    assert_select "td .badge", "Starting"
    post unschedule_account_campaign_url(c)
    perform_enqueued_jobs(only: SendCampaignJob)
    assert_equal ["draft", nil, []], [c.reload.status, c.unscheduled_reason, @calls]

    post send_now_account_campaign_url(c)
    perform_enqueued_jobs(only: SendCampaignJob)
    assert_equal ["sent", 3], [c.reload.status, @calls.size]
  end

  test "a segment that is removed while someone presses Send doesn't make it go to everyone" do
    c = campaign(all_subscribers_confirmed: false,
      segment: @team.segments.create!(name: "Only A", definition: {"predicate" => "external_id = 'a'"}))
    # As the person pressing Send saw it.
    seen = Campaign.find(c.id)
    c.update!(segment: nil)
    seen.send_now!
    perform_enqueued_jobs(only: SendCampaignJob)
    scheduler
    assert_equal ["draft", []], [c.reload.status, @calls]
    assert_match(/has no segment/, c.unscheduled_reason)
  end

  test "a campaign that is no longer valid can't be sent, and can go back to draft" do
    c = campaign
    c.update_columns(status: "scheduled", scheduled_for: 1.day.from_now, subject: "")
    post send_now_account_campaign_url(c)
    assert_includes flash[:alert], "Not sent."
    assert c.reload.scheduled_for.future?
    post unschedule_account_campaign_url(c)
    assert_equal "draft", c.reload.status
    assert_no_enqueued_jobs only: SendCampaignJob
  end

  test "someone on another team can't take a campaign off the schedule" do
    c = campaign
    c.update!(status: "scheduled", scheduled_for: 1.day.from_now)
    sign_out @user
    sign_in create(:onboarded_user)
    post unschedule_account_campaign_url(c)
    assert_equal "scheduled", c.reload.status
  end

  test "half-sent campaigns get the next free place before new ones" do
    fresh, resuming, stuck = Array.new(3) { campaign }
    fresh.update_columns(status: "scheduled", scheduled_for: 2.hours.ago)
    resuming.update_columns(status: "failed", resume_at: 1.minute.ago)
    stuck.update_columns(status: "sending", updated_at: 1.hour.ago)
    ScheduledCampaignDispatchJob.perform_now
    assert_equal [resuming, stuck, fresh].map(&:id), enqueued_jobs.map { it["arguments"].first }
  end

  test "agents are told when a send has to wait" do
    context = Mcp::Tool::Context.new(user: @user, team: @team)
    failed = campaign
    failed.update_columns(status: "failed")
    calls = -> {
      [Mcp::Tools::Campaigns::SendNow.new.call(arguments: {"id" => campaign.id, "all_subscribers" => true}, context: context),
        Mcp::Tools::Campaigns::ResumeSend.new.call(arguments: {"id" => failed.id}, context: context)].map { it.values_at(:status_after, :waiting_for_other_campaigns) }
    }
    assert_equal [["sending", false], ["sending", false]], calls.call
    2.times { going_out }
    assert_equal [["scheduled", true], ["failed", true]], calls.call
  end

  test "Amazon isn't asked for the limits every minute while a campaign waits" do
    2.times { going_out }
    asked = 0
    Aws.config[:sesv2][:stub_responses][:get_account] = ->(_) { (asked += 1) && {} }
    SendCampaignJob.perform_now(campaign.id)
    assert_equal 0, asked
  end
end
