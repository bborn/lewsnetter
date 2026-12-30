require "test_helper"

# The old "Welcome (sample)" template was a finished email with no {{body}}.
# Untouched, it can't be used to send. Any other template without {{body}}
# sends as before, with a warning.
class SampleTemplateTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  OLD = Rails.root.glob("test/fixtures/files/sample_templates/*.mjml").to_h { |path| [path.basename.to_s, path.read] }
  NO_BODY = "<mjml><mj-body><mj-section><mj-column><mj-text>Header</mj-text></mj-column></mj-section></mj-body></mjml>"

  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    sign_in @user
    @ctx = Mcp::Tool::Context.new(user: @user, team: @team)
    @sender = @team.sender_addresses.create!(email: "from@example.com", verified: true, ses_status: "verified")
    @team.subscribers.create!(email: "a@example.com", external_id: "a", subscribed: true)
    @original_ses = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
  end

  teardown { Rails.application.config.ses_client = @original_ses }

  def template(mjml) = @team.email_templates.create!(name: "Welcome (sample)", mjml_body: mjml)

  def campaign(template, **attributes)
    @team.campaigns.create!({subject: "News", body_markdown: "Our news#{EMAIL_FOOTER}", email_template: template,
                             sender_address: @sender, all_subscribers_confirmed: true}.merge(attributes))
  end

  def problems(campaign) = CampaignSendCheck.new(campaign).problems

  test "both old versions are recognised, also with other line endings, until somebody edits them" do
    assert_equal 2, OLD.size
    OLD.each do |name, mjml|
      [mjml, mjml.gsub("\n", "\r\n"), mjml.strip].each { assert Teams::SampleTemplate.untouched_old?(template(it)), name }
      refute Teams::SampleTemplate.untouched_old?(template(mjml.sub("Open the editor", "Shop now")))
    end
    refute Teams::SampleTemplate.untouched_old?(template(Teams::SampleTemplate::MJML))
    refute Teams::SampleTemplate.untouched_old?(nil)
  end

  test "a new team's sample goes out as the campaign's own text and an unsubscribe link, once each" do
    original = ENV.delete("LEWSNETTER_SKIP_SEEDING")
    team = create(:team, email_builder_enabled: false)
    ENV["LEWSNETTER_SKIP_SEEDING"] = original
    sample = team.email_templates.sole
    assert_empty EmailTemplateCheck.new(sample).warnings
    assert_empty EmailTemplateCheck.campaign_warnings(team.campaigns.sole)

    text = team.campaigns.sole.then { CampaignRenderer.new(campaign: it, subscriber: team.subscribers.first).call.text }
    assert_equal 1, text.scan("This is a sample campaign").size
    assert_includes text, "Welcome, Alice"

    own = team.campaigns.create!(subject: "Mine", body_markdown: "Only my words", email_template: sample)
    text = CampaignRenderer.new(campaign: own, subscriber: team.subscribers.first).call.text
    assert_match(/\AOnly my words\s+Unsubscribe \(http\S+\)\z/, text)
  ensure
    ENV["LEWSNETTER_SKIP_SEEDING"] = original
  end

  test "the untouched sample can't be sent, scheduled or used in a sequence, and a due campaign goes back to draft" do
    old = template(OLD.values.last)
    c = campaign(old)
    assert_equal [EmailTemplateCheck::OLD_SAMPLE], problems(c)
    assert_equal [EmailTemplateCheck::OLD_SAMPLE], problems(campaign(old, body_markdown: nil))

    post send_now_account_campaign_url(c)
    assert_includes flash[:alert], EmailTemplateCheck::OLD_SAMPLE

    result = Mcp::Tools::Campaigns::SendNow.new.invoke(arguments: {"id" => c.id, "all_subscribers" => true}, context: @ctx)
    refute result[:enqueued]
    assert_includes result[:error], "email_templates_update"

    c.update!(status: "scheduled", scheduled_for: 1.minute.ago)
    ScheduledCampaignDispatchJob.perform_now
    assert_equal ["draft", EmailTemplateCheck::OLD_SAMPLE, 0], [c.reload.status, c.unscheduled_reason, Delivery.count]

    sequence = @team.sequences.create!(name: "S", trigger_type: "event", trigger_event_name: "x", sender_address: @sender)
    sequence.steps.create!(subject: "One", body_markdown: "Hi", email_template: old, delay_minutes: 0)
    refute sequence.reload.update_with_email_check(status: "active")
    assert_includes sequence.errors.full_messages.join, EmailTemplateCheck::OLD_SAMPLE
  end

  test "a campaign that doesn't use the template's text isn't affected by it" do
    old = template(OLD.values.last)
    mjml = campaign(old, body_markdown: nil, body_mjml: "<mjml><mj-body><mj-section><mj-column><mj-text>#{EMAIL_FOOTER_MJML}</mj-text></mj-column></mj-section></mj-body></mjml>")
    assert_empty problems(mjml)
    assert_empty EmailTemplateCheck.campaign_warnings(mjml)
    assert_empty problems(campaign(old, plain_text_only: true))
  end

  test "any other template without {{body}} still sends, with a warning in the app and over MCP" do
    c = campaign(template(NO_BODY))
    assert_empty problems(c)

    get account_campaign_url(c)
    assert_includes response.body, ERB::Util.html_escape(EmailTemplateCheck::NO_BODY)
    get account_email_template_url(c.email_template)
    assert_includes response.body, ERB::Util.html_escape(EmailTemplateCheck::NO_BODY)
    refute_includes response.body, "Replace it with a blank layout"

    args = {"id" => c.id, "all_subscribers" => true}
    tools = Mcp::Tools::Campaigns
    created = tools::Create.new.invoke(arguments: {"subject" => "S", "body_markdown" => "Hi", "email_template_id" => c.email_template_id}, context: @ctx)
    updated = tools::Update.new.invoke(arguments: {"id" => c.id, "subject" => "S"}, context: @ctx)
    tested = tools::SendTest.new.invoke(arguments: {"id" => c.id}, context: @ctx)
    scheduled = tools::Schedule.new.invoke(arguments: args.merge("scheduled_for" => 1.day.from_now.iso8601), context: @ctx)
    sent = tools::SendNow.new.invoke(arguments: args, context: @ctx)
    [created, updated, tested, scheduled, sent].each { assert_equal [EmailTemplateCheck::NO_BODY], it[:warnings] }
    assert_equal ["sent", 1], [c.reload.status, c.deliveries.sent.count]
  end

  test "saving a template in the app warns when {{body}} is in the wrong place" do
    inside = ->(text) { "<mjml><mj-body><mj-section><mj-column><mj-text>#{text}</mj-text></mj-column></mj-section></mj-body></mjml>" }
    post account_team_email_templates_url(@team), params: {email_template: {name: "T", mjml_body: inside.call("{{body}}")}}
    assert_equal EmailTemplateCheck::STRAY_TAGS, flash[:alert]
    follow_redirect!
    assert_includes response.body, ERB::Util.html_escape(EmailTemplateCheck::STRAY_TAGS)

    patch account_email_template_url(@team.email_templates.last), params: {email_template: {mjml_body: "<mjml><mj-body>{{body}}</mj-body></mjml>"}}
    assert_nil flash[:alert]
  end

  test "one click replaces an untouched sample, and never an edited one" do
    old = template(OLD.values.first)
    get account_email_template_url(old)
    assert_select "form[action=?]", replace_sample_account_email_template_path(old)

    post replace_sample_account_email_template_url(old)
    assert_equal Teams::SampleTemplate::MJML, old.reload.mjml_body
    assert_empty problems(campaign(old))

    edited = template(OLD.values.first.sub("Welcome", "Hello"))
    post replace_sample_account_email_template_url(edited)
    assert_includes flash[:alert], "has been edited"
    assert_includes edited.reload.mjml_body, "Hello"
  end

  test "only people who can edit templates can replace the sample" do
    old = template(OLD.values.first)
    member = create(:onboarded_user)
    create(:membership, team: @team, user: member)
    stranger = create(:onboarded_user)

    [member, stranger].each do |user|
      sign_in user
      post replace_sample_account_email_template_url(old)
      assert Teams::SampleTemplate.untouched_old?(old.reload)
    end

    sign_in member
    get account_email_template_url(old)
    refute_includes response.body, "Replace it with a blank layout"
  end
end
