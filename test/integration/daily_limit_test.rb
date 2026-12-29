require "test_helper"
require "support/fake_ses"

# A campaign that is bigger than what its AWS account may send in 24 hours.
class DailyLimitTest < ActionDispatch::IntegrationTest
  include FakeSes
  include ActiveJob::TestHelper

  def queue_adapter_for_test = ActiveJob::QueueAdapters::TestAdapter.new

  setup do
    @max = 100
    @used = 0
    amazon
  end

  # Amazon, with `@max` emails a day of which `@used` were sent before.
  def amazon(&answer)
    ses(&answer)
    test = self
    Aws.config[:sesv2][:stub_responses][:get_account] = ->(_) { test.account }
    Aws.config[:sts] = {stub_responses: {get_caller_identity: {account: "111122223333"}}}
  end

  def account
    sent = @used + Delivery.where(sent_at: 24.hours.ago..).count
    {production_access_enabled: true, send_quota: {max_24_hour_send: @max.to_f, max_send_rate: 14.0, sent_last_24_hours: sent.to_f}}
  end

  def people(count)
    there = @team.subscribers.count
    now = Time.current
    Subscriber.insert_all!((there...count).map { |i| {team_id: @team.id, external_id: "p#{i}", email: "p#{i}@example.com", subscribed: true, created_at: now, updated_at: now} })
  end

  def scheduler
    perform_enqueued_jobs(only: SendCampaignJob) { ScheduledCampaignDispatchJob.perform_now }
  end

  # A draft for `count` people with 9:00 AM in New York as its date.
  def dated(count, max: @max)
    @max = max
    travel_to Time.utc(2026, 12, 29, 12)
    @user.update!(time_zone: "Eastern Time (US & Canada)")
    @at = Time.utc(2027, 1, 5, 14)
    people(count)
    campaign(scheduled_for: @at, all_subscribers_confirmed: false)
  end

  # With what Amazon says now.
  def page_of(campaign)
    @team.ses_configuration.reload.update_columns(quota_checked_at: nil)
    Ses::Pace.refresh(@team)
    get account_campaign_url(campaign)
    assert_response :ok
  end

  def buttons = css_select(".campaign-show-hero__actions form button").map { it.text.strip }

  def confirmation(label) = css_select("button").find { it.text.strip == label }["data-turbo-confirm"]

  # What the page put in that button's form.
  def form_params(path)
    css_select("form[action='#{path}']").sole.css("input[type=hidden]").to_h { [it["name"], it["value"]] }
  end

  def press_form(path) = post(path, params: form_params(path))

  def press_schedule(campaign) = press_form(schedule_account_campaign_path(campaign))

  def press(action, campaign, **params)
    post public_send(:"#{action}_account_campaign_url", campaign), params: params
    perform_enqueued_jobs(only: SendCampaignJob)
    campaign.reload
  end

  test "one that is too big isn't started, and the page offers to spread it" do
    people(120)
    c = press(:send_now, campaign)
    assert_equal ["draft", []], [c.status, @calls]
    get account_campaign_url(c)
    assert_select "[data-note=too-big]", /Up to 120 people would get this, and this AWS account may send 100 emails in 24 hours/
    assert_select "form[action='#{send_now_account_campaign_path(c)}'] button", 1
    assert_select "form[action='#{send_now_account_campaign_path(c)}'] button", /Send over 2 days/

    @used = 100
    c.update!(segment: @team.segments.create!(name: "A", predicate: "subscribers.external_id = 'a'"))
    press(:send_now, c)
    get account_campaign_url(c)
    assert_select "[data-note=too-big]", /Up to 1 person would get this,.*It has 0 left now\./m
    assert_select "form[action='#{send_now_account_campaign_path(c)}'] button", 2

    @used = 99
    assert_equal ["sent", 1], [press(:send_now, c).status, @calls.size]
  end

  test "one whose time comes when it doesn't fit goes back to draft and says why" do
    people(120)
    c = campaign(status: "scheduled", scheduled_for: 1.minute.ago)
    scheduler
    assert_equal ["draft", []], [c.reload.status, @calls]
    assert_match(/Up to 120 people would get this, and this AWS account may send 100/, c.unscheduled_reason)
    get account_campaign_url(c)
    assert_select "[data-note=too-big]", false, "said once"
    assert_select "form button", /Send over 2 days/
  end

  test "spread: a part a day, until everyone has had it once" do
    people(230)
    c = press(:send_now, campaign, spread_over_days: true)
    assert_equal ["failed", 90, true], [c.status, @calls.size, c.between_parts?]
    assert_in_delta 24.hours.from_now, c.resume_at, 5
    get account_campaign_url(c)
    assert_select "[data-note=between-parts]", /90 of 230 subscribers have been through the send\. The next part goes out by itself in (1 day|about 24 hours),/m
    assert_select ".campaign-show-hero .badge", "In parts"
    assert_select "form[action='#{resume_send_account_campaign_path(c)}']", 0
    assert_select "form[action='#{cancel_resume_account_campaign_path(c)}'] button", "Pause"

    scheduler
    assert_equal 90, @calls.size, "not before its time"
    travel 24.hours + 1.minute
    scheduler
    assert_equal ["failed", 180], [c.reload.status, @calls.size]
    travel 24.hours + 1.minute
    scheduler
    assert_equal ["sent", 230, 230], [c.reload.status, @calls.size, @calls.uniq.size]
    assert_equal [230, 0], c.stats.values_at("sent", "automatic_resumes")
    assert_not c.stats.key?("left_today")
  end

  test "spread: with too little of the day left it looks again in an hour, for as long as it takes" do
    @used = 85
    c = press(:send_now, campaign, spread_over_days: true)
    assert_equal ["sent", 3], [c.status, @calls.size], "three people do fit"

    @calls.clear
    people(60)
    c = press(:send_now, campaign, spread_over_days: true)
    7.times do
      assert_equal ["failed", []], [c.reload.status, @calls]
      assert_in_delta 1.hour.from_now, c.resume_at, 5
      travel 61.minutes
      scheduler
    end
    @used = 0
    travel 61.minutes
    scheduler
    assert_equal ["sent", 60], [c.reload.status, @calls.size]
  end

  test "spread: when Amazon says the day is used up before we do, the rest goes the next day" do
    people(60)
    amazon { |_, _| "LimitExceededException" if @calls.size == 21 }
    c = press(:send_now, campaign, spread_over_days: true)
    assert_equal ["failed", 20, true, nil], [c.status, c.stats["sent"], c.between_parts?, c.stats["blocked_reason"]]
    assert_in_delta 24.hours.from_now, c.resume_at, 5
    travel 24.hours + 1.minute
    scheduler
    assert_equal ["sent", 60, 60], [c.reload.status, c.stats["sent"], c.deliveries.where(status: "sent").count]
  end

  test "a spread one that Amazon turned away for now says that, and tries again like any other" do
    amazon { |_, _| TOO_FAST }
    c = press(:send_now, campaign, spread_over_days: true)
    assert_equal ["failed", false, 1], [c.status, c.between_parts?, c.stats["automatic_resumes"]]
    get account_campaign_url(c)
    assert_select "[data-note=automatic-resume]", /by itself in 5 minutes/
    amazon
    travel 6.minutes
    scheduler
    assert_equal "sent", c.reload.status
  end

  test "Amazon's own no stops one that isn't spread, and the page offers to spread the rest" do
    amazon { |_, _| "LimitExceededException" if @calls.size == 2 }
    c = press(:send_now, campaign)
    assert_equal ["failed", nil, false], [c.status, c.resume_at, c.between_parts?]
    @used = 99
    press(:resume_send, c)
    assert_equal 2, @calls.size
    get account_campaign_url(c)
    assert_select "[data-note=too-big]", /2 people would get this/
    assert_select "form[action='#{resume_send_account_campaign_path(c)}'] button", /Send the rest over 2 days/

    @used = 0
    assert_equal ["sent", 4], [press(:resume_send, c, spread_over_days: true).status, @calls.size]
  end

  test "people who are skipped don't use up the part" do
    people(120)
    skipped = @team.subscribers.order(:id).limit(100)
    skipped.each { @team.suppressions.create!(email: it.email, reason: "manual") }
    c = press(:send_now, campaign, spread_over_days: true)
    assert_equal ["sent", 20], [c.status, @calls.size]
  end

  test "an edit between two parts waits for a person, and Resume keeps to the parts" do
    people(200)
    c = press(:send_now, campaign, spread_over_days: true)
    c.update!(subject: "Fixed")
    travel 25.hours
    scheduler
    assert_equal 90, @calls.size
    get account_campaign_url(c)
    assert_select "[data-note=between-parts]", false
    press(:resume_send, c)
    assert_equal ["failed", 180, true], [c.status, @calls.size, c.between_parts?]
  end

  test "a template changed while a part was going out waits for a person too" do
    people(200)
    template = @team.email_templates.create!(name: "T", mjml_body: "<mjml><mj-body>{{body}}</mj-body></mjml>")
    segment = @team.segments.create!(name: "All", predicate: "subscribers.subscribed = 1")
    c = campaign(segment: segment)
    amazon { |_, _| segment.update_columns(definition: segment.definition.to_h.merge("x" => 1)) if @calls.size == 5 }
    press(:send_now, c, spread_over_days: true)
    assert_equal ["failed", nil, false], [c.status, c.resume_at, c.between_parts?]
    assert_includes c.stats["blocked_reason"], SendCampaignJob::CHANGED
    assert template
  end

  test "campaigns on one AWS account count each other's emails" do
    people(60)
    going = campaign
    going.update_columns(status: "sending")
    c = press(:send_now, campaign)
    assert_equal ["draft", []], [c.status, @calls]
    get account_campaign_url(c)
    assert_select "[data-note=too-big]", /It has 40 left now for this one, because other campaigns are going out/

    going.update_columns(spread_over_days: true, stats: {"left_today" => 10})
    other = create(:team)
    other.create_ses_configuration!(encrypted_access_key_id: "OTHER", encrypted_secret_access_key: "s", region: "us-east-1", status: "verified")
    50.times { |i| other.subscribers.create!(external_id: i.to_s, email: "o#{i}@example.com", subscribed: true) }
    other.campaigns.create!(subject: "Busy", body_markdown: "Hi").update_columns(status: "sending")
    assert_equal ["sent", 60], [press(:send_now, c).status, @calls.size]
  end

  test "a segment rule the database refuses doesn't get in the way of this campaign or another" do
    broken = @team.segments.create!(name: "Broken", predicate: "subscribers.external_id = 'a'")
    broken.update_columns(definition: {"predicate" => "email ="})
    campaign(segment: broken).update_columns(status: "sending", updated_at: Time.current)
    assert_equal "sent", press(:send_now, campaign).status
    c = campaign(segment: broken)
    SendCampaignJob.perform_now(c.id)
    assert_equal "failed", c.reload.status
    assert_match(/Predicate failed/, c.stats["errors"].join)
  end

  test "no limit, or none we know of, stops nothing" do
    people(120)
    @max = -1
    assert_equal "sent", press(:send_now, campaign).status
    @max = 0
    assert_equal "sent", press(:send_now, campaign, spread_over_days: true).status
    assert_equal 240, @calls.size
  end

  test "what was sent long ago doesn't count when Amazon doesn't answer" do
    people(60)
    @team.ses_configuration.update_columns(quota_max_send_24h: 100, quota_sent_last_24h: 100, quota_checked_at: 2.hours.ago, aws_account_id: "111122223333")
    Aws.config[:sesv2][:stub_responses][:get_account] = "InternalFailure"
    c = campaign
    assert_nil c.daily_limit_problem
    @team.ses_configuration.update_columns(quota_checked_at: 59.minutes.ago)
    assert_match(/0 left now/, Campaign.find(c.id).daily_limit_problem)
  end

  test "a send cut off by a restart isn't stopped for the limit, and a part keeps to it" do
    people(120)
    Ses::Pace.refresh(@team)
    job = SendCampaignJob.new
    [[false, 120], [true, 90]].each do |spread, sent|
      @calls.clear
      Delivery.delete_all
      c = campaign(spread_over_days: spread)
      c.update_columns(status: "sending", updated_at: 2.minutes.ago, sending_job_id: "#{job.job_id}:1", sending_version: c.made_of_version)
      job.arguments = [c.id]
      job.perform_now
      assert_equal sent, @calls.size
    end
  end

  test "pressing Send again with the other choice keeps a waiting campaign waiting" do
    people(80)
    c = campaign(status: "scheduled", scheduled_for: 1.minute.ago)
    [true, false].each do |spread|
      assert c.send_now!(spread: spread)
      assert_equal ["scheduled", spread], [c.reload.status, c.spread_over_days?]
    end
  end

  test "choosing to spread one that is scheduled for later isn't an edit" do
    people(120)
    time = 1.day.from_now.change(usec: 0)
    c = campaign(status: "scheduled", scheduled_for: time)
    c.update!(spread_over_days: true)
    assert_equal ["scheduled", time, nil], c.reload.values_at(:status, :scheduled_for, :unscheduled_reason)
    c.update!(spread_over_days: false, subject: "Something else")
    assert_equal ["draft", Campaign::EDITED_AFTER_SCHEDULING], c.reload.values_at(:status, :unscheduled_reason)
  end

  test "the browser keeps someone's unsaved text while a part can still be edited" do
    people(120)
    c = campaign
    kept = -> { get(account_campaign_url(c)) && css_select("[data-controller=forget-unsaved-campaign]").empty? }
    assert kept.call
    press(:send_now, c, spread_over_days: true)
    assert c.between_parts? && kept.call
    press(:cancel_resume, c)
    assert !c.between_parts? && kept.call
    c.update_columns(spread_over_days: false)
    press(:resume_send, c, spread_over_days: true)
    assert c.between_parts? && kept.call, "Send the rest over N days"
    travel(25.hours) { scheduler }
    assert_equal ["sent", false], [c.reload.status, kept.call]
  end

  test "spread: rows that share an address don't use up the part, or hold up the others" do
    @max = 20
    people(43)
    @team.subscribers.order(:id).limit(31).update_all(email: "same@example.com")
    c = press(:send_now, campaign, spread_over_days: true)
    assert_equal ["sent", 13, 30], [c.status, @calls.size, c.stats["duplicates"]]
  end

  test "one scheduled for later: the note is about that day, the buttons about now" do
    people(60)
    @used = 60
    c = campaign(status: "scheduled", scheduled_for: 1.day.from_now)
    Ses::Pace.refresh(@team)
    get account_campaign_url(c)
    assert_select "[data-note=too-big]", false
    assert_select "form button", /Send now over 2 days/
    press(:send_now, c)
    assert_match(/Up to 60 people would get this.* It has 40 left now/, flash[:alert])
    assert_equal ["scheduled", []], [c.status, @calls]

    @max = 50
    Ses::Pace.refresh(@team)
    c.update!(spread_over_days: true)
    get account_campaign_url(c)
    assert_select "[data-note=spread]", /Goes out over about 2 days/
    assert_equal ["Send now over 3 days", "Unschedule"], buttons.first(2)
  end

  test "scheduling checks the whole day's limit only, and a spread one starts by itself" do
    people(120)
    context = Mcp::Tool::Context.new(user: @user, team: @team)
    c = campaign
    arguments = {"id" => c.id, "scheduled_for" => 1.hour.from_now.iso8601, "all_subscribers" => true}
    schedule = ->(**more) { Mcp::Tools::Campaigns::Schedule.new.invoke(arguments: arguments.merge(more.stringify_keys), context: context) }
    error = assert_raises(Mcp::Tool::ArgumentError) { schedule.call }
    assert_match(/may send 100 emails.*pass spread_over_days: true/, error.message)

    @used = 100
    small = campaign(segment: @team.segments.create!(name: "A", predicate: "subscribers.external_id = 'a'"))
    assert Mcp::Tools::Campaigns::Schedule.new.invoke(arguments: arguments.merge("id" => small.id, "scheduled_for" => 2.days.from_now.iso8601), context: context)[:scheduled]
    @used = 0

    assert schedule.call(spread_over_days: true)[:campaign][:spread_over_days]
    get account_campaign_url(c)
    assert_select "[data-note=spread]", /over about 2 days/
    travel 61.minutes
    scheduler
    assert_equal ["failed", 90, true], [c.reload.status, @calls.size, c.between_parts?]
  end

  test "a draft with a date that needs several days is scheduled over them, in one press" do
    c = dated(1200, max: 450)
    page_of c
    assert_equal ["Schedule for Jan 5, 9:00 AM, over 3 days", "Send now over 3 days"], buttons.first(2)
    assert_equal "This campaign starts on Jan 5, 9:00 AM, Eastern Time (US & Canada), and goes to 1,200 subscribers as of now, over about 3 days. Each part goes out by itself. Schedule it?", confirmation(buttons.first)
    assert_match(/\AThis sends to 1,200 subscribers over about 3 days,.* and ignores the date, Jan 5, 9:00 AM\. The first part goes out now\./, confirmation(buttons.second))
    assert_select ".campaign-show-callout", {text: /limit|schedule/i, count: 1}
    assert_select "[data-note=not-scheduled]", /Not scheduled yet\..*It would go to 1,200 subscribers: Everyone subscribed\. Your AWS account's daily limit spreads that over about 3 days\./m

    press_schedule c
    assert_equal ["scheduled", @at, true, true], c.reload.values_at(:status, :scheduled_for, :spread_over_days, :all_subscribers_confirmed)
    page_of c
    assert_equal ["Send now over 3 days", "Unschedule"], buttons.first(2)
    assert_select "[data-note=spread]", /Goes out over about 3 days/

    travel_to @at
    scheduler
    assert_equal ["failed", 405, true], [c.reload.status, @calls.size, c.between_parts?]
  end

  test "the number of days for now and for the date are each their own" do
    c = dated(80)
    @used = 100
    page_of c
    assert_equal ["Schedule for Jan 5, 9:00 AM", "Send now over 2 days"], buttons.first(2)
    assert_match(/The first part goes out when enough of today's limit is free again/, confirmation(buttons.second))
    assert_select "[data-note=too-big]", 0
    assert_select "[data-note=not-scheduled]", {text: /days/, count: 0}
    press_schedule c
    assert_equal ["scheduled", false], c.reload.values_at(:status, :spread_over_days)

    @used = 0
    page_of c
    assert_equal ["Send now", "Unschedule"], buttons.first(2)
    @used = 90
    c = dated(190)
    page_of c
    assert_equal ["Schedule for Jan 5, 9:00 AM, over 3 days", "Send now over 4 days"], buttons.first(2)
  end

  test "both buttons of a draft with a date do what they say when it needs several days" do
    c = dated(120)
    page_of c
    press_form send_now_account_campaign_path(c)
    perform_enqueued_jobs(only: SendCampaignJob)
    assert_equal [true, 90], [c.reload.between_parts?, @calls.size]
  end

  test "one that grew while the page was open is refused, and then offered over several days" do
    c = dated(80)
    page_of c
    form = form_params(schedule_account_campaign_path(c))
    people(120)
    post schedule_account_campaign_url(c), params: form
    assert_equal "Not scheduled. Up to 120 people would get this, and this AWS account may send 100 emails in 24 hours.", flash[:alert]
    assert_equal ["draft", @at, false], c.reload.values_at(:status, :scheduled_for, :spread_over_days)
    follow_redirect!
    assert_equal "Schedule for Jan 5, 9:00 AM, over 2 days", buttons.first
    press_schedule c
    assert_equal ["scheduled", true], c.reload.values_at(:status, :spread_over_days)
  end

  test "it asks Amazon first, so a limit that went down counts" do
    c = dated(80)
    page_of c
    form = form_params(schedule_account_campaign_path(c))
    @max = 50
    travel 2.hours
    post schedule_account_campaign_url(c), params: form
    assert_match(/may send 50 emails/, flash[:alert])
    assert_equal "draft", c.reload.status
  end

  test "moving the date keeps the choice, and scheduling again asks afresh" do
    c = dated(120)
    page_of c
    press_schedule c
    patch account_campaign_url(c), params: {campaign: {scheduled_for: "2027-01-06T09:00"}}
    assert_equal ["scheduled", @at + 1.day, true], c.reload.values_at(:status, :scheduled_for, :spread_over_days)

    post unschedule_account_campaign_url(c)
    @max = 500
    travel 2.hours
    page_of c
    assert_equal ["Schedule for Jan 6, 9:00 AM", "Send now"], buttons.first(2)
    press_schedule c
    assert_equal ["scheduled", false], c.reload.values_at(:status, :spread_over_days)
  end

  test "a scheduled one that grew says how to spread it" do
    c = dated(80)
    page_of c
    press_schedule c
    people(120)
    page_of c
    assert_equal ["Send now over 2 days", "Unschedule"], buttons.first(2)
    assert_select "[data-note=too-big]", /To spread it over about 2 days, unschedule it and schedule it again/
  end

  test "without a limit, or when Amazon doesn't say, a date is as if it fits" do
    c = dated(120)
    [-1, 0].each do |max|
      @max = max
      page_of c
      assert_equal ["Schedule for Jan 5, 9:00 AM", "Send now"], buttons.first(2)
    end
    @team.ses_configuration.update_columns(quota_max_send_24h: nil, quota_checked_at: nil)
    Aws.config[:sesv2][:stub_responses][:get_account] = "InternalFailure"
    get account_campaign_url(c)
    assert_equal ["Schedule for Jan 5, 9:00 AM", "Send now"], buttons.first(2)
    press_schedule c
    assert_equal ["scheduled", false], c.reload.values_at(:status, :spread_over_days)
  end

  test "an agent's schedule is checked in the same place, and one that fits isn't spread" do
    c = dated(120)
    context = Mcp::Tool::Context.new(user: @user, team: @team)
    schedule = ->(**more) { Mcp::Tools::Campaigns::Schedule.new.invoke(arguments: {"id" => c.id, "scheduled_for" => @at.iso8601, "all_subscribers" => true, **more.stringify_keys}, context: context) }
    error = assert_raises(Mcp::Tool::ArgumentError) { schedule.call }
    assert_equal "Not scheduled. Up to 120 people would get this, and this AWS account may send 100 emails in 24 hours. #{Mcp::Tool::SendGuard::SPREAD_IT}", error.message
    assert_equal ["draft", false], c.reload.values_at(:status, :spread_over_days)
    assert schedule.call(spread_over_days: true)[:campaign][:spread_over_days]
    @max = 500
    travel 2.hours
    assert_equal false, schedule.call[:campaign][:spread_over_days]
  end

  test "the send and resume tools refuse one that is too big, or spread it" do
    people(120)
    context = Mcp::Tool::Context.new(user: @user, team: @team)
    c = campaign
    call = ->(tool, **more) { tool.new.invoke(arguments: {"id" => c.id, "all_subscribers" => true, **more.stringify_keys}, context: context) }
    refused = call.call(Mcp::Tools::Campaigns::SendNow)
    assert_equal [false, "draft"], refused.values_at(:enqueued, :status_after)
    assert_match(/pass spread_over_days: true/, refused[:error])
    assert call.call(Mcp::Tools::Campaigns::SendNow, spread_over_days: true)[:spread_over_days]
    perform_enqueued_jobs(only: SendCampaignJob)
    assert_equal 90, @calls.size

    c.reload.update_columns(resume_at: nil, spread_over_days: false)
    assert_match(/30 people/, call.call(Mcp::Tools::Campaigns::ResumeSend)[:error])
    assert call.call(Mcp::Tools::Campaigns::ResumeSend, spread_over_days: true)[:enqueued]
    assert c.reload.spread_over_days?
    assert call.call(Mcp::Tools::Campaigns::ResumeSend)[:spread_over_days], "it stays spread"
  end
end
