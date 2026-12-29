require "test_helper"

# Every way to start a send goes through the same rules (CampaignSendCheck):
# SES connected, an unsubscribe link, a postal address.
class MarketingEmailRulesTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  BARE = "<mjml><mj-body><mj-section><mj-column><mj-text>Hi</mj-text>%s</mj-column></mj-section></mj-body></mjml>"
  LINK = '<mj-text><a href="{{unsubscribe_url}}">Unsubscribe</a></mj-text>'
  ADDRESS = "<mj-text>123 Main St, Austin, TX 78701</mj-text>"

  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    sign_in @user
    @ctx = Mcp::Tool::Context.new(user: @user, team: @team)
    @sender = @team.sender_addresses.create!(email: "from@example.com", name: "Sender", verified: true, ses_status: "verified")
    @a = @team.subscribers.create!(email: "a@example.com", external_id: "a", subscribed: true)
    @b = @team.subscribers.create!(email: "b@example.com", external_id: "b", subscribed: true)
    @original_ses = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
  end

  teardown { Rails.application.config.ses_client = @original_ses }

  def campaign(mjml = BARE % "", **attributes)
    @team.campaigns.create!(subject: "News", body_mjml: mjml, sender_address: @sender,
      all_subscribers_confirmed: true, **attributes)
  end

  def save_address(address = "9 High Street\nBristol BS1 4AA")
    (@team.ses_configuration || @team.build_ses_configuration).update!(physical_postal_address: address)
    @team.reload
  end

  def problems(campaign) = CampaignSendCheck.new(Campaign.find(campaign.id)).problems

  test "the check names each missing thing" do
    assert_equal [CampaignSendCheck::NO_UNSUBSCRIBE_LINK, CampaignSendCheck::NO_POSTAL_ADDRESS], problems(campaign)
    assert_equal [CampaignSendCheck::NO_POSTAL_ADDRESS], problems(campaign(BARE % LINK))
    assert_equal [CampaignSendCheck::NO_UNSUBSCRIBE_LINK], problems(campaign(BARE % ADDRESS))
    in_production { assert_equal [CampaignSendCheck::NO_SES], problems(campaign(BARE % (LINK + ADDRESS))) }
  end

  test "a campaign with no sender is refused everywhere, with how to set one" do
    c = campaign(BARE % (LINK + ADDRESS), sender_address: nil)
    args = {"id" => c.id, "all_subscribers" => true}
    assert_equal [CampaignSendCheck::NO_SENDER], problems(c)

    post send_now_account_campaign_url(c)
    assert_includes flash[:alert], CampaignSendCheck::NO_SENDER

    result = Mcp::Tools::Campaigns::SendNow.new.invoke(arguments: args, context: @ctx)
    refute result[:enqueued]
    assert_includes result[:error], "no sender address"
    assert_includes result[:error], "sender_address_id"

    error = assert_raises(Mcp::Tool::ArgumentError) do
      Mcp::Tools::Campaigns::Schedule.new.invoke(arguments: args.merge("scheduled_for" => 1.day.from_now.iso8601), context: @ctx)
    end
    assert_includes error.message, "campaigns_update"
    assert_equal "draft", c.reload.status

    test = Mcp::Tools::Campaigns::SendTest.new.invoke(arguments: {"id" => c.id}, context: @ctx)
    assert_includes test[:blocking_real_send].sole, "sender_addresses_list"

    # The author reads this one in the app, so it has no tool names.
    c.update_columns(status: "failed")
    result = Mcp::Tools::Campaigns::ResumeSend.new.invoke(arguments: args, context: @ctx)
    assert_includes result[:error], "sender_address_id"
    assert_equal CampaignSendCheck::NO_SENDER, c.reload.stats["blocked_reason"]
    post resume_send_account_campaign_url(c)
    assert_includes flash[:alert], CampaignSendCheck::NO_SENDER

    c.update_columns(status: "scheduled", scheduled_for: 1.minute.ago)
    ScheduledCampaignDispatchJob.perform_now
    assert_equal ["draft", CampaignSendCheck::NO_SENDER, 0], [c.reload.status, c.unscheduled_reason, Delivery.count]
  end

  test "an address typed into the template is enough when none is saved" do
    assert_nil @team.ses_configuration&.physical_postal_address
    assert_empty problems(campaign(BARE % (LINK + ADDRESS)))
  end

  test "a hidden or placeholder unsubscribe link doesn't count" do
    hidden = '<mj-text><a style="display:none" href="{{unsubscribe_url}}">Unsubscribe</a></mj-text>'
    placeholder = '<mj-text><a href="{{unsubscribe_link}}">Unsubscribe</a></mj-text>'
    [hidden, placeholder].each do |link|
      assert_equal [CampaignSendCheck::NO_UNSUBSCRIBE_LINK], problems(campaign(BARE % (link + ADDRESS)))
    end
  end

  test "a saved address is added once to HTML and plain-text emails" do
    save_address("9 <High> Street\nBristol BS1 4AA")
    line = "9 <High> Street, Bristol BS1 4AA"

    html_campaign = campaign(BARE % LINK)
    rendered = CampaignRenderer.new(campaign: html_campaign, subscriber: @a).call
    assert_equal 1, rendered.html.scan(ERB::Util.html_escape(line)).size
    assert_operator rendered.html.index("High"), :<, rendered.html.rindex("</body>")
    assert rendered.text.end_with?(line)
    assert_empty problems(html_campaign)

    plain = @team.campaigns.create!(subject: "Plain", plain_text_only: true, sender_address: @sender, body_markdown: "Hi\n\n{{unsubscribe_url}}")
    assert CampaignRenderer.new(campaign: plain, subscriber: @a).call.text.end_with?("\n\n#{line}")
    assert_empty problems(plain)

    placed = campaign(BARE % "#{LINK}<mj-text>{{sender_postal_address}}</mj-text>")
    rendered = CampaignRenderer.new(campaign: placed, subscriber: @a).call
    assert_equal 1, rendered.html.scan("Bristol").size
  end

  test "a saved address is not added to a transactional sequence" do
    save_address
    step = create(:sequence, team: @team, transactional: true).steps.create!(delay_minutes: 0, subject: "Receipt", body_markdown: "Thanks")
    assert_equal "Thanks", CampaignRenderer.new(campaign: step.campaign, subscriber: @a).call.text
  end

  test "the Send button refuses and says what to fix" do
    c = campaign
    post send_now_account_campaign_url(c)

    assert_redirected_to account_campaign_url(c)
    assert_includes flash[:alert], "no unsubscribe link"
    assert_includes flash[:alert], "no postal address"
    # The job records a reason, so nil means it never started.
    assert_equal ["draft", nil, 0], [c.reload.status, c.unscheduled_reason, Delivery.count]

    ready = campaign(BARE % (LINK + ADDRESS))
    in_production { post send_now_account_campaign_url(ready) }
    assert_includes flash[:alert], "Connect Amazon SES"
    assert_equal ["draft", 0], [ready.reload.status, Delivery.count]
  end

  test "the Resume button refuses, and a campaign that is ready still sends" do
    c = campaign
    c.update_columns(status: "failed")
    post resume_send_account_campaign_url(c)
    assert_includes flash[:alert], "no unsubscribe link"
    assert_equal "failed", c.reload.status
    assert_includes c.stats["blocked_reason"], "no unsubscribe link"

    c.update!(body_mjml: BARE % (LINK + ADDRESS))
    post resume_send_account_campaign_url(c)
    assert_equal ["sent", 2], [c.reload.status, c.deliveries.sent.count]
  end

  test "a send stuck in sending with something to fix becomes failed, so it can be edited and resumed" do
    stuck = -> { campaign.tap { it.update_columns(status: "sending", updated_at: 1.day.ago) } }

    from_button = stuck.call
    post resume_send_account_campaign_url(from_button)
    from_mcp = stuck.call
    result = Mcp::Tools::Campaigns::ResumeSend.new.invoke(arguments: {"id" => from_mcp.id, "all_subscribers" => true}, context: @ctx)
    assert_equal "failed", result[:status_after]
    from_job = stuck.call
    SendCampaignJob.perform_now(from_job.id, resume: true)

    [from_button, from_mcp, from_job].each do |c|
      assert_equal "failed", c.reload.status
      assert_includes c.stats["blocked_reason"], "no unsubscribe link"
    end

    running = campaign.tap { it.update_columns(status: "sending", updated_at: Time.current) }
    refute running.block_resume!("reason")
    assert_equal "sending", running.reload.status
  end

  test "a test send goes out and says what blocks the real one" do
    post test_send_account_campaign_url(campaign)
    assert_includes flash[:notice], "Test email sent"
    assert_includes flash[:notice], "no unsubscribe link"

    post test_send_account_campaign_url(campaign(BARE % (LINK + ADDRESS)))
    assert_equal "Test email sent to #{@user.email}.", flash[:notice]

    in_production { post test_send_account_campaign_url(campaign) }
    assert_includes flash[:alert], "Connect Amazon SES"
  end

  test "the MCP tools refuse to send, schedule and resume" do
    c = campaign
    args = {"id" => c.id, "all_subscribers" => true}

    result = Mcp::Tools::Campaigns::SendNow.new.invoke(arguments: args, context: @ctx)
    refute result[:enqueued]
    assert_includes result[:error], "no unsubscribe link"

    error = assert_raises(Mcp::Tool::ArgumentError) do
      Mcp::Tools::Campaigns::Schedule.new.invoke(arguments: args.merge("scheduled_for" => 1.day.from_now.iso8601), context: @ctx)
    end
    assert_includes error.message, "no postal address"
    assert_equal "draft", c.reload.status

    c.update_columns(status: "failed", all_subscribers_confirmed: false)
    result = Mcp::Tools::Campaigns::ResumeSend.new.invoke(arguments: args, context: @ctx)
    refute result[:enqueued]
    assert_includes result[:error], "no unsubscribe link"
    refute c.reload.all_subscribers_confirmed
    assert_nil c.unscheduled_reason

    test = Mcp::Tools::Campaigns::SendTest.new.invoke(arguments: {"id" => c.id}, context: @ctx)
    assert test[:sent]
    assert_equal 2, test[:blocking_real_send].size
  end

  test "a scheduled campaign that isn't ready goes back to draft with the reason" do
    c = campaign(status: "scheduled", scheduled_for: 1.minute.ago)
    ScheduledCampaignDispatchJob.perform_now

    c.reload
    assert_equal ["draft", nil, 0], [c.status, c.scheduled_for, c.deliveries.count]
    assert_includes c.unscheduled_reason, "no unsubscribe link"

    get account_campaign_url(c)
    assert_includes response.body, "This email has no unsubscribe link."
  end

  test "no SES outside development: a due campaign goes back to draft and nothing is recorded as sent" do
    c = campaign(BARE % (LINK + ADDRESS), status: "scheduled", scheduled_for: 1.minute.ago)
    in_production { ScheduledCampaignDispatchJob.perform_now }

    assert_equal ["draft", CampaignSendCheck::NO_SES, 0], [c.reload.status, c.unscheduled_reason, Delivery.count]
  end

  test "a send that hits a non-compliant email stops, and the resume mails the rest once" do
    @team.update!(marketing_send_gap_hours: 24)
    conditional = LINK.sub("<a", '{% unless plan == "free" %}<a').sub("</a>", "</a>{% endunless %}")
    @b.update!(custom_attributes: {plan: "free"})
    c = campaign(BARE % (conditional + ADDRESS))

    SendCampaignJob.perform_now(c.id)

    c.reload
    assert_equal "failed", c.status
    assert_includes c.stats["blocked_reason"], "no unsubscribe link"
    assert_equal [1, 0], [c.stats["sent"], c.stats["failed"]]
    assert_equal [@a.id], c.deliveries.pluck(:subscriber_id)
    assert_equal [1, 0], [@a, @b].map { it.reload.times_contacted }
    assert_equal [true, false], [@a, @b].map { it.last_marketing_sent_at.present? }

    get account_campaign_url(c)
    assert_includes response.body, "This email has no unsubscribe link."

    # Unfixed, a resume stays put.
    SendCampaignJob.perform_now(c.id, resume: true)
    assert_equal ["failed", 1], [c.reload.status, c.deliveries.count]

    c.update!(body_mjml: BARE % (LINK + ADDRESS))
    SendCampaignJob.perform_now(c.id, resume: true)
    c.reload
    assert_equal ["sent", 2, nil], [c.status, c.stats["sent"], c.stats["blocked_reason"]]
    assert_equal [1, 1], [@a, @b].map { it.reload.times_contacted }
    assert_equal 2, c.deliveries.sent.count
  end

  test "an error while checking an email is recorded for that person, not swallowed" do
    c = campaign(BARE % (LINK + ADDRESS))
    original = PostalAddress.method(:us_address?)
    PostalAddress.define_singleton_method(:us_address?) { |_text| raise "check broke" }

    assert_raises(RuntimeError) { CampaignSendCheck.new(c).problems }
    result = SesSender.send_bulk(campaign: c, subscribers: [@a])
    assert_equal [[], 1], [result.message_ids, result.failed.size]
    assert_equal [["failed", "render_failed: check broke"]], c.deliveries.pluck(:status, :error_message)
  ensure
    PostalAddress.define_singleton_method(:us_address?, original)
  end

  test "a sequence can't be activated until its emails are ready" do
    @team.update!(sequences_enabled: true)
    sequence = create(:sequence, team: @team, sender_address: @sender)
    sequence.steps.create!(delay_minutes: 0, subject: "Welcome", body_markdown: "Hi")

    patch account_sequence_url(sequence), params: {sequence: {status: "active"}}
    assert_response :unprocessable_entity
    assert_includes CGI.unescapeHTML(response.body), "\"Welcome\": This email has no unsubscribe link."
    assert_equal "draft", sequence.reload.status

    tool = Mcp::Tools::Sequences::Update.new
    activate = ->(**more) { tool.invoke(arguments: {"id" => sequence.id, "status" => "active", **more.stringify_keys}, context: @ctx) }
    error = assert_raises(Mcp::Tool::ArgumentError) { activate.call }
    assert_includes error.message, "no unsubscribe link"

    assert_equal "active", activate.call(transactional: true)[:sequence][:status]
    sequence.reload.update!(status: "paused")
    # Turning it back into marketing in the same save doesn't get it past.
    assert_raises(Mcp::Tool::ArgumentError) { activate.call(transactional: false) }
    assert_equal ["paused", true], [sequence.reload.status, sequence.transactional]
    in_production { refute sequence.update(status: "active") }
  end

  test "activating renders the emails outside the database transaction" do
    sequence = create(:sequence, team: @team, sender_address: @sender)
    sequence.steps.create!(delay_minutes: 0, subject: "Welcome", body_markdown: "Hi#{EMAIL_FOOTER}")
    outside = ActiveRecord::Base.connection.open_transactions
    seen = []
    render = CampaignRenderer.instance_method(:call)
    CampaignRenderer.define_method(:call) do
      seen << ActiveRecord::Base.connection.open_transactions
      render.bind_call(self)
    end

    assert sequence.update_with_email_check(status: "active")
    assert_equal [outside], seen
  ensure
    CampaignRenderer.define_method(:call, render)
  end

  test "a sequence step that isn't ready waits, without a Delivery or a used attempt" do
    @team.update!(sequences_enabled: true, marketing_send_gap_hours: 24)
    sequence = create(:sequence, team: @team, sender_address: @sender, status: "active")
    step = sequence.steps.create!(delay_minutes: 0, subject: "Welcome", body_markdown: "Hi")
    enrollment = sequence.enroll!(@a)

    travel 1.minute do
      SequenceStepSendJob.perform_now(enrollment.id, 0)
      enrollment.reload
      assert_equal ["active", 0, 0], [enrollment.state, enrollment.current_step, enrollment.attempts]
      assert_equal 1.hour.from_now, enrollment.next_send_at
    end
    assert_equal [0, 0, nil], [Delivery.count, @a.reload.times_contacted, @a.last_marketing_sent_at]
    assert_includes sequence.reload.sending_blocked_reason, "\"Welcome\": This email has no unsubscribe link."
    listed = Mcp::Tools::Sequences::List.new.invoke(arguments: {}, context: @ctx)[:sequences].first
    assert_equal sequence.sending_blocked_reason, listed[:sending_blocked_reason]
    get account_sequence_url(sequence)
    assert_select "[data-note=sending-blocked]", /Emails in this sequence are waiting/

    step.update!(body_markdown: "Hi#{EMAIL_FOOTER}")
    travel 62.minutes do
      SequenceStepSendJob.perform_now(enrollment.id, 0)
    end
    assert_equal ["completed", 1], [enrollment.reload.state, @a.deliveries.sent.count]
    assert_nil sequence.reload.sending_blocked_reason
  end

  test "the reason a sequence is waiting belongs to the step, and goes when nobody is waiting for it" do
    @team.update!(sequences_enabled: true)
    sequence = create(:sequence, team: @team, sender_address: @sender, status: "active")
    first = sequence.steps.create!(delay_minutes: 0, subject: "Welcome", body_markdown: "Hi#{EMAIL_FOOTER}")
    second = sequence.steps.create!(delay_minutes: 0, subject: "Tips", body_markdown: "Hi")
    blocked, fine = [@a, @b].map { sequence.enroll!(it) }

    travel 1.minute do
      2.times { SequenceStepSendJob.perform_now(blocked.id, it) }
      SequenceStepSendJob.perform_now(fine.id, 0)
    end
    assert_equal [1, 1], [blocked, fine].map { it.reload.current_step }
    assert_match(/\A"Tips": This email has no unsubscribe link/, sequence.reload.sending_blocked_reason)

    [blocked, fine].each { it.exit!("unsubscribed") }
    assert_nil sequence.reload.sending_blocked_reason
    assert second.reload.sending_blocked_reason

    second.update!(delay_minutes: 5)
    assert second.sending_blocked_reason
    second.update!(body_markdown: "Hello")
    assert_nil second.sending_blocked_reason
    assert_nil first.reload.sending_blocked_reason
  end

  test "a click while the next step is held back still counts" do
    @team.update!(sequences_enabled: true)
    sequence = create(:sequence, team: @team, sender_address: @sender, status: "active")
    sequence.steps.create!(delay_minutes: 0, subject: "Welcome", body_markdown: "Hi#{EMAIL_FOOTER}", action_trigger: "click", action_exit: true)
    sequence.steps.create!(delay_minutes: 0, subject: "Tips", body_markdown: "Hi")
    enrollment = sequence.enroll!(@a)

    travel(1.minute) { 2.times { SequenceStepSendJob.perform_now(enrollment.id, it) } }
    assert_equal ["active", 1, 0], [enrollment.reload.state, enrollment.current_step, enrollment.pending_action_step]
    assert enrollment.pending_action_since

    ClickEvent.create!(delivery: @a.deliveries.sole, url: "https://example.com", clicked_at: Time.current)
    travel(62.minutes) { SequenceStepSendJob.perform_now(enrollment.id, 1) }
    assert_equal ["exited", "clicked"], [enrollment.reload.state, enrollment.exit_reason]
  end

  test "the postal address can be saved in the settings and over MCP" do
    get account_team_email_sending_url(@team)
    assert_select "textarea[name='team_ses_configuration[physical_postal_address]']"
    patch account_team_email_sending_url(@team), params: {team_ses_configuration: {physical_postal_address: "1 Main St\nAustin, TX 78701"}}
    assert_equal "1 Main St\nAustin, TX 78701", @team.reload.ses_configuration.physical_postal_address

    tool = Mcp::Tools::Team::UpdateSettings.new
    result = tool.invoke(arguments: {"physical_postal_address" => "PO Box 9, Reno, NV 89501"}, context: @ctx)
    assert_equal "PO Box 9, Reno, NV 89501", result[:physical_postal_address]
    assert_includes tool.approval_summary(arguments: {"physical_postal_address" => "PO Box 9"}, context: @ctx), "PO Box 9"
    assert_nil tool.invoke(arguments: {"physical_postal_address" => nil}, context: @ctx)[:physical_postal_address]
  end
end
