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
    assert_select "[data-note=waiting-for-room]", /starts by itself/

    busy.update_columns(status: "sent")
    get account_campaign_url(c)
    assert_select "[data-note=waiting-for-room]", false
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

  test "Amazon isn't asked for the limits every minute while a campaign waits" do
    2.times { going_out }
    asked = 0
    Aws.config[:sesv2][:stub_responses][:get_account] = ->(_) { (asked += 1) && {} }
    SendCampaignJob.perform_now(campaign.id)
    assert_equal 0, asked
  end
end
