require "test_helper"
require "support/fake_ses"

# Scheduling a campaign from its page, and changing one's mind.
class CampaignScheduleTest < ActionDispatch::IntegrationTest
  include FakeSes
  include ActiveJob::TestHelper

  NEW_YORK = "Eastern Time (US & Canada)"

  def queue_adapter_for_test = ActiveJob::QueueAdapters::TestAdapter.new

  setup do
    ses
    travel_to Time.utc(2026, 12, 29, 12)
    @user.update!(time_zone: NEW_YORK)
    @at = Time.utc(2027, 1, 5, 14)
  end

  # What the every-minute job would do. Amazon is a stub.
  def scheduler
    perform_enqueued_jobs(only: SendCampaignJob) { ScheduledCampaignDispatchJob.perform_now }
  end

  def page_of(campaign)
    get account_campaign_url(campaign)
    assert_response :ok
  end

  # Presses the page's button with what the page put in it.
  def press_schedule(campaign)
    form = css_select("form[action='#{schedule_account_campaign_path(campaign)}']").first
    assert form, "no Schedule button"
    post form["action"], params: form.css("input[type=hidden]").to_h { [it["name"], it["value"]] }
  end

  def save(campaign, **changes) = patch(account_campaign_url(campaign), params: {campaign: changes})

  def api_headers
    app = create(:platform_application, team: @team)
    token = Doorkeeper::AccessToken.create!(resource_owner_id: @user.id, application: app, scopes: "read write delete", token: SecureRandom.hex)
    {"Authorization" => "Bearer #{token.token}"}
  end

  def buttons = css_select(".campaign-show-hero__actions form button").map { it.text.strip }

  def confirmation(label) = css_select("button").find { it.text.strip == label }["data-turbo-confirm"]

  test "a draft with a date can be scheduled, and goes out at its time and not before" do
    c = campaign(scheduled_for: @at, all_subscribers_confirmed: false)
    page_of c
    assert_equal ["Schedule for Jan 5, 9:00 AM", "Send now"], buttons.first(2)
    assert_select "[data-note=time-zone]", NEW_YORK
    assert_select "[data-note=not-scheduled]", /Nothing goes out until you press Schedule/
    assert_equal "This campaign goes out on Jan 5, 9:00 AM, #{NEW_YORK}, to 3 subscribers as of now. Schedule it?", confirmation("Schedule for Jan 5, 9:00 AM")
    assert_match(/to 3 subscribers right away and ignores the date, Jan 5, 9:00 AM\./, confirmation("Send now"))

    press_schedule c
    assert_equal "Scheduled for Jan 5, 9:00 AM, #{NEW_YORK}.", flash[:notice]
    assert_equal ["scheduled", @at, true], c.reload.values_at(:status, :scheduled_for, :all_subscribers_confirmed)
    page_of c
    assert_select ".campaign-show-hero__subhead", /Scheduled for Jan 5, 9:00 AM, Eastern Time/
    assert_equal ["Send now", "Unschedule"], buttons.first(2)

    travel_to @at - 1.minute
    scheduler
    assert_equal ["scheduled", []], [c.reload.status, @calls]
    travel_to @at
    scheduler
    assert_equal ["sent", 3], [c.reload.status, @calls.size]
  end

  test "an unscheduled campaign keeps its date and doesn't go out" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    post unschedule_account_campaign_url(c)
    assert_equal ["draft", @at], c.reload.values_at(:status, :scheduled_for)
    travel_to @at + 1.hour
    scheduler
    assert_equal ["draft", []], [c.reload.status, @calls]
  end

  test "the date isn't kept when its time passed before the click, or with a reason" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    stale = Campaign.find(c.id)
    travel_to @at + 1.minute
    page_of c
    assert_includes buttons, "Back to draft"
    assert stale.unschedule!
    assert_equal ["draft", nil], c.reload.values_at(:status, :scheduled_for)

    c.update!(status: "scheduled", scheduled_for: @at + 1.day)
    c.unschedule!("Something to fix")
    assert_equal ["draft", nil, "Something to fix"], c.reload.values_at(:status, :scheduled_for, :unscheduled_reason)
  end

  test "Send now on a scheduled campaign sends right away" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    post send_now_account_campaign_url(c)
    perform_enqueued_jobs(only: SendCampaignJob)
    assert_equal ["sent", 3], [c.reload.status, @calls.size]
  end

  test "a draft without a date only has Send" do
    page_of campaign
    assert_equal "Send to 3 subscribers →", buttons.first
    assert_not_includes buttons, "Send now"
    assert_select "form[action*='/schedule']", 0
  end

  test "a draft whose date has passed has Send, and says so" do
    c = campaign(scheduled_for: 1.day.ago)
    page_of c
    assert_equal "Send to 3 subscribers →", buttons.first
    assert_select "[data-note=date-passed]", /The date you set has passed.*Dec 28, 7:00 AM/m
    assert_select "form[action='#{schedule_account_campaign_path(c)}']", 0
    assert_raises(Campaign::NotScheduled) { c.schedule!(at: c.scheduled_for, all_subscribers: true) }

    # It passed while the page was open.
    c.update!(scheduled_for: @at)
    page_of c
    travel_to @at + 1.minute
    press_schedule c
    assert_equal "Not scheduled. #{Campaign::DATE_PASSED}", flash[:alert]
    assert_equal "draft", c.reload.status
  end

  test "Schedule checks what Send checks" do
    c = campaign(scheduled_for: @at)
    page_of c
    c.update!(sender_address: nil)
    press_schedule c
    assert_equal "Not scheduled. #{CampaignSendCheck::NO_SENDER}", flash[:alert]

    page_of c
    assert_select "[data-note=setup]", /choose who it’s from/
    assert_select "form[action='#{schedule_account_campaign_path(c)}']", 0
    c.update!(sender_address: @sender, body_markdown: "No footer")
    page_of c
    press_schedule c
    assert_includes flash[:alert], CampaignSendCheck::NO_UNSUBSCRIBE_LINK
    assert_equal "draft", c.reload.status
  end

  test "the segment and date that were on the page are the ones that count" do
    c = campaign(scheduled_for: @at, all_subscribers_confirmed: false,
      segment: @team.segments.create!(name: "Only A", definition: {"predicate" => "external_id = 'a'"}))
    page_of c
    c.update!(segment: nil)
    press_schedule c
    assert_equal "Not scheduled. #{Campaign::CHANGED_SINCE}", flash[:alert]
    page_of c
    c.update!(scheduled_for: @at + 1.day)
    press_schedule c
    assert_equal "Not scheduled. #{Campaign::CHANGED_SINCE}", flash[:alert]
    assert_equal "draft", c.reload.status
    # Without a page, someone still has to have confirmed that it's everyone.
    error = assert_raises(Campaign::NotScheduled) { c.schedule!(at: @at, all_subscribers: false) }
    assert_equal Campaign::NOBODY_CONFIRMED, error.message
  end

  test "a campaign that was sent from another tab can't be scheduled" do
    c = campaign(scheduled_for: @at)
    page_of c
    c.update_columns(status: "sending")
    press_schedule c
    assert_includes flash[:alert], "Not scheduled."
    assert_equal "sending", c.reload.status
  end

  test "someone on another team can't schedule it" do
    c = campaign(scheduled_for: @at)
    sign_out @user
    sign_in create(:onboarded_user)
    post schedule_account_campaign_url(c), params: {at: @at.iso8601}
    assert_equal "draft", c.reload.status
  end

  test "a request without a real date is refused" do
    c = campaign(scheduled_for: @at)
    post schedule_account_campaign_url(c), params: {at: "soon"}
    assert_response :bad_request
    save c, scheduled_for: "soon"
    assert_response :bad_request
    assert_equal ["draft", @at], c.reload.values_at(:status, :scheduled_for)
  end

  test "a later date moves a scheduled campaign" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    get edit_account_campaign_url(c)
    assert_select "#campaign_scheduled_for[value='2027-01-05T09:00']"
    assert_select "#campaign_scheduled_for ~ p", /A later date moves it\. Clearing the date or changing anything else makes it a draft again\..*Times are in Eastern Time \(US & Canada\), your time zone\./m
    save c, scheduled_for: "2027-01-06T10:00"
    assert_equal ["scheduled", Time.utc(2027, 1, 6, 15)], c.reload.values_at(:status, :scheduled_for)
  end

  test "clearing the date makes it a draft and says so" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    save c, scheduled_for: ""
    assert_equal ["draft", nil], c.reload.values_at(:status, :scheduled_for)
    assert_includes flash[:notice], "This campaign is a draft again"
  end

  test "clearing the date of one that is due makes it a draft, and changes nothing once it has started" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    travel_to @at + 1.minute
    save c, scheduled_for: ""
    assert_equal ["draft", nil], c.reload.values_at(:status, :scheduled_for)

    c.update_columns(status: "sending", scheduled_for: @at)
    save c, scheduled_for: ""
    assert_response :unprocessable_entity
    assert_equal ["sending", @at], c.reload.values_at(:status, :scheduled_for)

    # It started after this one was loaded, on the API's way in.
    c.update_columns(status: "scheduled")
    stale = Campaign.find(c.id)
    c.update_columns(status: "sending")
    stale.update!(scheduled_for: nil)
    assert_equal ["sending", @at], c.reload.values_at(:status, :scheduled_for)
  end

  test "a save that arrives while the campaign starts changes nothing" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    # The send gets the lock first, after the save has loaded the campaign.
    starts = Module.new do
      define_method(:with_lock) do |*args, &block|
        self.class.where(id: id).update_all(status: "sending")
        super(*args, &block)
      end
    end
    original = Campaign.method(:find)
    Campaign.define_singleton_method(:find) { |*args| original.call(*args).extend(starts) }
    save c, subject: "Too late", scheduled_for: "2027-01-06T10:00"
    assert_response :unprocessable_entity
    assert_equal ["sending", @at, "News"], c.reload.values_at(:status, :scheduled_for, :subject)
  ensure
    Campaign.define_singleton_method(:find, original)
  end

  test "a date in the past is refused in the form, with the reason" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    save c, scheduled_for: "2026-12-29T06:59"
    assert_response :unprocessable_entity
    assert_select "body", /Scheduled for has already passed\. Pick a later time, or clear it\./
    assert_select "#campaign_scheduled_for[value='2026-12-29T06:59']"
    assert_equal ["scheduled", @at], c.reload.values_at(:status, :scheduled_for)

    post account_team_campaigns_url(@team), params: {campaign: {subject: "New", body_markdown: "Hi", scheduled_for: "2026-12-29T06:59"}}
    assert_response :unprocessable_entity
  end

  test "a date left alone in the form stays as it was, seconds and all" do
    exact = @at + 42.seconds
    c = campaign(status: "scheduled", scheduled_for: exact)
    save c, subject: "New subject", scheduled_for: "2027-01-05T09:00"
    assert_equal ["draft", exact, "New subject"], c.reload.values_at(:status, :scheduled_for, :subject)

    old = campaign(scheduled_for: 1.day.ago)
    save old, subject: "New subject", scheduled_for: "2026-12-28T07:00"
    assert_equal "New subject", old.reload.subject, "a date that passed by itself doesn't block other changes"
  end

  test "an edited campaign is a draft with its date, and one press schedules it again" do
    footer = "<mjml><mj-body><mj-section><mj-column><mj-text>{{body}}#{EMAIL_FOOTER_MJML}</mj-text></mj-column></mj-section></mj-body></mjml>"
    templates = %w[One Two].map { |name| create(:email_template, team: @team, name: name, mjml_body: footer) }
    segment = @team.segments.create!(name: "Only A", definition: {"predicate" => "external_id = 'a'"})
    sender = @team.sender_addresses.create!(email: "second@example.com", name: "Second", verified: true, ses_status: "verified")
    edits = {subject: "New subject", email_template_id: templates.last.id, segment_id: segment.id, sender_address_id: sender.id}
    ways = {
      page: ->(c, name, value) { save c, scheduled_for: "2027-01-05T09:00", **((name == :email_template_id) ? {delivery_format: value.to_s} : {name => value}) },
      api: ->(c, name, value) { patch "/api/v1/campaigns/#{c.id}", params: {campaign: {name => value}}, headers: api_headers, as: :json },
      mcp: ->(c, name, value) { Mcp::Tools::Campaigns::Update.new.invoke(arguments: {"id" => c.id, name.to_s => value}, context: Mcp::Tool::Context.new(user: @user, team: @team)) }
    }

    ways.to_a.product(edits.to_a).each do |(way, edit), (name, value)|
      c = campaign(status: "scheduled", scheduled_for: @at, plain_text_only: false, email_template: templates.first)
      edit.call(c, name, value)
      assert_equal ["draft", @at, value], c.reload.values_at(:status, :scheduled_for, name), "#{name} by #{way}"
      page_of c
      assert_equal "Schedule for Jan 5, 9:00 AM", buttons.first
      press_schedule c
      assert_equal ["scheduled", @at], c.reload.values_at(:status, :scheduled_for), "#{name} by #{way}"
    end
  end

  test "text and date changed in one save: a draft with the new date, and one note about it" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    get edit_account_campaign_url(c)
    assert_select "#campaign_scheduled_for ~ p", /Clearing the date or changing anything else makes it a draft again\./
    save c, subject: "New subject", scheduled_for: "2027-01-06T09:00"
    assert_match(/This campaign is a draft again/, flash[:notice])
    assert_equal ["draft", @at + 1.day, "New subject"], c.reload.values_at(:status, :scheduled_for, :subject)
    page_of c
    assert_equal "Schedule for Jan 6, 9:00 AM", buttons.first
    assert_select ".campaign-show-callout", {text: /schedule/i, count: 1}
    assert_select "[data-note=not-scheduled]", /Not scheduled any more\.\s+It was edited after it was scheduled\./
    travel_to @at + 2.days
    scheduler
    assert_equal ["draft", []], [c.reload.status, @calls]
  end

  test "text changed together with a date that has passed is refused, and nothing changes" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    save c, subject: "New subject", scheduled_for: "2026-12-01T09:00"
    assert_response :unprocessable_entity
    assert_select "p", /Scheduled for has already passed/
    assert_equal ["scheduled", @at], c.reload.values_at(:status, :scheduled_for)
    assert_not_equal "New subject", c.subject
  end

  test "text changed and the date cleared in one save is a draft without a date" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    save c, subject: "New subject", scheduled_for: ""
    assert_equal ["draft", nil, "New subject"], c.reload.values_at(:status, :scheduled_for, :subject)
    page_of c
    assert_equal "Send to 3 subscribers →", buttons.first
    assert_select ".campaign-show-callout", /It was edited after it was scheduled/
  end

  test "an edit after its time has come offers no old date" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    travel_to @at + 1.minute
    save c, subject: "Late edit", scheduled_for: "2027-01-05T09:00"
    assert_equal ["draft", nil], c.reload.values_at(:status, :scheduled_for)
    page_of c
    assert_equal "Send to 3 subscribers →", buttons.first
  end

  # An agent leaves fields out and ends lines with \n. A browser sends all of
  # them, with \r\n.
  test "changing only the time keeps it scheduled, although the form sends every field" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    body = c.body_markdown
    assert_includes body, "\n"
    save c, subject: c.subject, preheader: "", body_mjml: "", body_markdown: body.gsub("\n", "\r\n"),
      segment_id: "", sender_address_id: @sender.id.to_s, delivery_format: "plain_text", scheduled_for: "2027-01-06T09:00"
    assert_equal ["scheduled", @at + 1.day, body, nil], c.reload.values_at(:status, :scheduled_for, :body_markdown, :preheader)
    save c, preheader: "Now with one", scheduled_for: "2027-01-06T09:00"
    assert_equal ["draft", "Now with one"], c.reload.values_at(:status, :preheader)
  end

  test "teammates see the same moment on their own clocks, everywhere" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    {NEW_YORK => ["Jan 5, 9:00 AM", "EST", "2027-01-05T09:00"], "Tokyo" => ["Jan 5, 11:00 PM", "JST", "2027-01-05T23:00"]}.each do |zone, (label, short, value)|
      @user.update!(time_zone: zone)
      page_of c
      assert_select ".campaign-show-hero__subhead", /#{Regexp.escape(label)}, #{Regexp.escape(zone)}/
      assert_select ".campaign-show-meta__row", /#{label}\s+· #{Regexp.escape(zone)}/
      get edit_account_campaign_url(c)
      assert_select "#campaign_scheduled_for[value='#{value}']"
      get account_team_campaigns_url(@team)
      assert_select "tr[data-id='#{c.id}']", /#{label} #{short}/
      get account_team_url(@team)
      assert_equal 2, css_select("body").text.scan("#{label} #{short}").size
    end
  end

  test "without a time zone of their own it says which one is used and where to choose" do
    c = campaign(scheduled_for: @at)
    @user.update_columns(time_zone: nil)
    @team.update_columns(time_zone: "London")
    page_of c
    assert_select "[data-note=time-zone]", /London/
    assert_select "[data-note=time-zone] a[href='#{edit_account_user_path(@user)}']", "Set your time zone"
    get edit_account_campaign_url(c)
    assert_select "#campaign_scheduled_for ~ p", /Times are in London, your team's time zone\. Set your time zone\./
    @team.update_columns(time_zone: nil)
    get edit_account_campaign_url(c)
    assert_select "#campaign_scheduled_for ~ p", /Times are in UTC\. Set your time zone\./
    @user.update!(time_zone: NEW_YORK)
    page_of c
    assert_select "[data-note=time-zone] a", 0
  end

  test "the page says which one it is when a time happens twice" do
    c = campaign
    save c, scheduled_for: "2027-11-07T01:30"
    assert_equal Time.utc(2027, 11, 7, 6, 30), c.reload.scheduled_for
    page_of c
    assert_select "[data-note=twice]", /1:30 AM happens twice that day.*second one/
    # The first one, set by an agent, stays the first when the form is saved.
    c.update!(scheduled_for: Time.utc(2027, 11, 7, 5, 30))
    save c, subject: "Edited", scheduled_for: "2027-11-07T01:30"
    assert_equal ["Edited", Time.utc(2027, 11, 7, 5, 30)], c.reload.values_at(:subject, :scheduled_for)
  end

  test "a draft's date isn't called scheduled on the team's page" do
    campaign(scheduled_for: @at)
    get account_team_url(@team)
    assert_select "td", {text: /Scheduled Jan/, count: 0}
  end
end
