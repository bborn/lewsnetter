require "test_helper"
require "support/fake_ses"

# A campaign that was due and couldn't go out is a draft again. The team's
# admins get an email about it, because nobody may be looking at its page.
class CampaignNotSentEmailTest < ActionDispatch::IntegrationTest
  include FakeSes
  include ActiveJob::TestHelper
  include ActionMailer::TestHelper

  def queue_adapter_for_test = ActiveJob::QueueAdapters::TestAdapter.new

  setup do
    ses
    @user.verify_email!
    @user.update!(time_zone: "Central Time (US & Canada)")
  end

  # One that has no sender address any more when its time comes.
  def broken(**) = campaign(status: "scheduled", scheduled_for: Time.utc(2026, 1, 5, 15), sender_address: nil, subject: "January\n news", **)

  def scheduler
    perform_enqueued_jobs { ScheduledCampaignDispatchJob.perform_now }
    ActionMailer::Base.deliveries
  end

  test "says which campaign, when it was due, why, and where to fix it" do
    c = broken
    mail = scheduler.sole
    assert_equal [[@user.email], "Not sent: January news"], [mail.to, mail.subject]
    [mail.html_part, mail.text_part].each do |part|
      text = Nokogiri::HTML(part.decoded).text.squish
      assert_includes text, "\"January news\" was due to go out on Monday, January 5 at 9:00 AM CST"
      assert_includes text, "Why: #{CampaignSendCheck::NO_SENDER}"
      assert_includes part.decoded, account_campaign_url(c, host: "example.com").sub(%r{.*/account}, "/account")
      assert_includes text, "you're an admin of #{@team.name}"
    end
    assert_equal ["draft", 1], [c.reload.status, scheduler.size], "once"
  end

  test "for every reason it can come back to draft" do
    broken(sender_address: @sender, all_subscribers_confirmed: false)
    assert_includes scheduler.sole.text_part.decoded, "without a segment"

    ActionMailer::Base.deliveries.clear
    Aws.config[:sesv2][:stub_responses][:get_account] = {production_access_enabled: true, send_quota: {max_24_hour_send: 2.0, max_send_rate: 14.0, sent_last_24_hours: 0.0}}
    Aws.config[:sts] = {stub_responses: {get_caller_identity: {account: "111122223333"}}}
    broken(sender_address: @sender, subject: "Tom <b>& Jerry</b>")
    mail = scheduler.sole
    assert_includes mail.text_part.decoded, "Why: Up to 3 people would get this, and this AWS account may send 2 emails in 24 hours."
    assert_includes mail.text_part.decoded, "\"Tom <b>& Jerry</b>\" was due"
    assert_includes mail.html_part.decoded, "Tom &lt;b&gt;&amp; Jerry&lt;/b&gt;"
  end

  test "goes to the admins with a verified address, and not to the team's sync app" do
    admin, unverified, editor, agent = Array.new(4) { create(:onboarded_user) }
    [admin, editor, agent].each(&:verify_email!)
    unverified.update_columns(email_verified_at: nil)
    [[admin, "admin"], [unverified, "admin"], [editor, "editor"], [agent, "admin"]].each do |user, role|
      create(:membership, team: @team, user: user, user_email: user.email, role_ids: [role], platform_agent: user == agent)
    end
    broken
    assert_equal [@user.email, admin.email].sort, scheduler.flat_map(&:to).sort
  end

  test "not to an address that changed while the email waited" do
    broken
    perform_enqueued_jobs(except: ActionMailer::MailDeliveryJob) { ScheduledCampaignDispatchJob.perform_now }
    @user.update_columns(email: "someone.else@example.test", email_verified_at: nil)
    perform_enqueued_jobs
    assert_empty ActionMailer::Base.deliveries
  end

  test "a campaign that isn't valid any more comes back to draft too" do
    template = create(:email_template, team: @team)
    c = broken(sender_address: @sender, email_template: template, plain_text_only: false, body_markdown: nil)
    template.update_columns(mjml_body: nil)
    assert_not c.reload.valid?
    scheduler
    assert_equal ["draft", 1], [c.reload.status, scheduler.size]
    assert c.unscheduled_reason.present?
  end

  test "shows the subject people would read, and doesn't say nothing went out when some did" do
    c = broken
    c.update_columns(subject: "{% if first_name %}{{ first_name }}, your January news{% else %}Your January news{% endif %}")
    c.deliveries.create!(subscriber: @team.subscribers.first, status: "sent", ses_message_id: "m1")
    mail = scheduler.sole
    assert_equal "Not sent: Your January news", mail.subject
    [mail.html_part, mail.text_part].each do |part|
      text = Nokogiri::HTML(part.decoded).text.squish
      assert_includes text, "but it couldn't be sent. It's a draft again."
      assert_not_includes text, "No emails went out"
    end
  end

  test "nothing when a person did it, or when a stopped send waits for one" do
    get root_url
    mine = campaign(status: "scheduled", scheduled_for: 1.hour.from_now)
    post unschedule_account_campaign_url(mine)
    edited = campaign(status: "scheduled", scheduled_for: 1.minute.ago)
    edited.update!(subject: "Better")
    assert_equal %w[draft draft], [mine, edited].map { it.reload.status }

    stopped = campaign(status: "failed", sender_address: nil)
    stopped.update_columns(resume_at: 1.minute.ago)
    assert_empty scheduler
    assert_equal CampaignSendCheck::NO_SENDER, stopped.reload.stats["blocked_reason"]
  end
end
