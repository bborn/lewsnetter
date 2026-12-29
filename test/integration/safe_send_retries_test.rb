require "test_helper"

# What happens to each person when Amazon SES doesn't take an email. Runs
# through the real AWS client, whose answers are set by `ses`, so the calls
# counted here are the ones Amazon would have seen.
class SafeSendRetriesTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  TOO_FAST = "TooManyRequestsException"
  NO_CONNECTION = Seahorse::Client::NetworkingError.new(Net::OpenTimeout.new("execution expired"))
  NO_ANSWER = Seahorse::Client::NetworkingError.new(Net::ReadTimeout.new)

  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    @team.update!(sequences_enabled: true)
    sign_in @user
    @team.create_ses_configuration!(encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "secret",
      region: "us-east-1", status: "verified")
    @sender = @team.sender_addresses.create!(email: "from@example.com", name: "Sender", verified: true, ses_status: "verified")
    @a, @b, @c = %w[a b c].map { |n| @team.subscribers.create!(email: "#{n}@example.com", external_id: n, subscribed: true) }
    @original_ses = Rails.application.config.ses_client
    Rails.application.config.ses_client = nil
    @original_aws = Aws.config[:sesv2]
    @calls = []
    @waits = waits = []
    @original_pause = SesSender.method(:pause)
    SesSender.define_singleton_method(:pause) { |seconds| waits << seconds }
  end

  teardown do
    Rails.application.config.ses_client = @original_ses
    Aws.config[:sesv2] = @original_aws
    SesSender.define_singleton_method(:pause, @original_pause)
  end

  # Answers each send_email call with the block's result: an error, or
  # anything else for "accepted". The block gets the address and how many
  # times that address has been tried, counting this one.
  def ses(&answer)
    calls = @calls
    Aws.config[:sesv2] = {stub_responses: {send_email: ->(context) do
      email = context.params[:destination][:to_addresses].first
      calls << email
      result = answer&.call(email, calls.count(email))
      (result.is_a?(String) || result.is_a?(Exception)) ? result : {message_id: SecureRandom.uuid}
    end}}
  end

  def campaign(**attributes)
    @team.campaigns.create!(subject: "News", plain_text_only: true, body_markdown: "Hi#{EMAIL_FOOTER}",
      sender_address: @sender, all_subscribers_confirmed: true, **attributes)
  end

  def sequence_with(*subjects, **first_step)
    sequence = create(:sequence, team: @team, sender_address: @sender, status: "active")
    subjects.each_with_index do |subject, i|
      sequence.steps.create!(delay_minutes: 0, subject: subject, body_markdown: "Hi#{EMAIL_FOOTER}", **(i.zero? ? first_step : {}))
    end
    sequence
  end

  def rows(campaign) = campaign.deliveries.order(:subscriber_id).map { [it.subscriber.email[0], it.status, it.failure_kind] }

  test "too fast or no connection: waits, tries again, and everyone gets one email" do
    [TOO_FAST, NO_CONNECTION].each do |error|
      @calls.clear
      @waits.clear
      ses { |email, try| error if email == "a@example.com" && try <= 3 }
      c = campaign
      SendCampaignJob.perform_now(c.id)

      assert_equal %w[a a a a b c], @calls.map { it[0] }
      assert_equal [1, 2, 4], @waits
      assert_equal [["a", "sent", nil], ["b", "sent", nil], ["c", "sent", nil]], rows(c)
      assert_equal ["sent", 3, 0], [c.reload.status, c.stats["sent"], c.stats["failed"]]
    end
  end

  test "no answer: one call, never another, and the row says we don't know" do
    @team.update!(marketing_send_gap_hours: 24)
    [NO_ANSWER, "InternalServiceErrorException"].each do |error|
      @calls.clear
      Subscriber.update_all(last_marketing_sent_at: nil)
      ses { |email, _| error if email == "a@example.com" }
      c = campaign
      SendCampaignJob.perform_now(c.id)

      assert_equal %w[a b c], @calls.map { it[0] }
      assert_equal ["a", "failed", "unknown"], rows(c).first
      assert_equal ["sent", 2, 1], [c.reload.status, c.stats["sent"], c.stats["failed"]]
      assert_equal [1, 1], c.delivery_stats.values_at(:failed, :unconfirmed)
      # They may have the email, so the send gap counts it.
      assert @a.reload.last_marketing_sent_at

      c.update_columns(status: "failed")
      SendCampaignJob.perform_now(c.id, resume: true)
      assert_equal %w[a b c], @calls.map { it[0] }
      get account_campaign_deliveries_url(c)
      assert_includes response.body, "Not confirmed"
    end
  end

  # The offline client used elsewhere here never repeats a call, whatever its
  # settings, so this one talks to a real server that answers 500.
  test "the AWS library doesn't repeat a send by itself" do
    server = TCPServer.new("127.0.0.1", 0)
    requests = Queue.new
    thread = Thread.new do
      loop do
        socket = server.accept
        length = 0
        while (line = socket.gets) && line != "\r\n"
          length = line.split(":").last.to_i if line.match?(/\Acontent-length:/i)
        end
        requests << socket.read(length)
        socket.write("HTTP/1.1 500 Internal Server Error\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
        socket.close
      end
    end
    Aws.config[:sesv2] = {endpoint: "http://127.0.0.1:#{server.addr[1]}"}

    result = SesSender.send_bulk(campaign: campaign, subscribers: [@a])

    assert_equal [1, [@a]], [requests.size, result.unconfirmed]
  ensure
    thread&.kill
    server&.close
  end

  test "SES refuses one email: that person fails, the rest go out" do
    ses { |email, _| "MessageRejected" if email == "a@example.com" }
    c = campaign
    SendCampaignJob.perform_now(c.id)

    assert_equal %w[a b c], @calls.map { it[0] }
    assert_equal ["a", "failed", "refused"], rows(c).first
    assert_equal 0, c.delivery_stats[:unconfirmed]
    assert_nil @a.reload.last_marketing_sent_at
  end

  test "SES keeps turning us away: the send stops, carries on by itself, and nobody is lost or mailed twice" do
    ses { |email, _| TOO_FAST unless email == "a@example.com" }
    c = campaign
    freeze_time do
      SendCampaignJob.perform_now(c.id)
      assert_equal ["failed", 5.minutes.from_now], [c.reload.status, c.resume_at]
    end
    assert_equal [1, 2, 4, 8], @waits
    assert_equal %w[a b b b b b], @calls.map { it[0] }
    assert_equal [["a", "sent", nil]], rows(c)
    assert_equal [1, 0], c.stats.values_at("sent", "failed")
    assert_nil @b.reload.last_marketing_sent_at

    get account_campaign_url(c)
    assert_includes CGI.unescapeHTML(response.body), "Amazon SES said we're sending too fast for this account."
    assert_select "[data-note=automatic-resume]", /in about 5 minutes/

    # Too early: nothing. Still turned away: a longer wait.
    ScheduledCampaignDispatchJob.perform_now
    SendCampaignJob.perform_now(c.id, resume: true, from_scheduler: true)
    assert_equal 6, @calls.size
    travel 6.minutes do
      ScheduledCampaignDispatchJob.perform_now
      assert_in_delta 15.minutes.from_now, c.reload.resume_at, 1.second
    end

    ses
    @calls.clear
    travel 30.minutes do
      ScheduledCampaignDispatchJob.perform_now
    end
    assert_equal %w[b c], @calls.map { it[0] }
    assert_equal ["sent", nil, 3, 0], [c.reload.status, c.resume_at, *c.stats.values_at("sent", "failed")]
  end

  test "carrying on by itself gives up after the last wait" do
    ses { TOO_FAST }
    c = campaign
    SendCampaignJob.perform_now(c.id)
    waits = [c.reload.resume_at]
    while c.resume_at
      travel_to(c.resume_at + 1.second) { ScheduledCampaignDispatchJob.perform_now }
      waits << c.reload.resume_at
    end
    assert_equal [SendCampaignJob::RESUME_WAITS.size + 1, "failed", 0], [waits.size, c.status, c.deliveries.count]
  end

  test "editing a stopped campaign keeps it from carrying on by itself" do
    ses { TOO_FAST }
    c = campaign
    SendCampaignJob.perform_now(c.id)
    assert c.reload.resume_at

    c.update!(body_markdown: "Half finished#{EMAIL_FOOTER}")
    assert_nil c.reload.resume_at
    ses
    travel(1.hour) { ScheduledCampaignDispatchJob.perform_now }
    assert_equal ["failed", 0], [c.reload.status, c.deliveries.count]

    SendCampaignJob.perform_now(c.id, resume: true)
    assert_equal ["sent", 3], [c.reload.status, c.deliveries.sent.count]
  end

  test "daily limit or paused account: the send stops at once and waits for a person" do
    ses { "SendingPausedException" }
    c = campaign
    SendCampaignJob.perform_now(c.id)

    assert_equal [1, []], [@calls.size, @waits]
    assert_equal ["failed", nil, 0], [c.reload.status, c.resume_at, c.deliveries.count]
    assert_match(/paused for this AWS account/, c.stats["blocked_reason"])
  end

  test "someone who unsubscribes while the send is stopped isn't mailed" do
    ses { |email, _| TOO_FAST unless email == "a@example.com" }
    c = campaign
    SendCampaignJob.perform_now(c.id)
    @b.update!(subscribed: false)
    ses
    @calls.clear
    travel(6.minutes) { ScheduledCampaignDispatchJob.perform_now }
    assert_equal %w[c], @calls.map { it[0] }
  end

  test "a worker killed before the send starts over, one killed during it doesn't" do
    ses
    c = campaign
    c.update_columns(status: "sending", updated_at: 1.hour.ago)
    c.deliveries.create!(subscriber: @a, status: "preparing", created_at: 1.hour.ago)
    c.deliveries.create!(subscriber: @b, status: "sending", created_at: 1.hour.ago)
    assert_equal 2, c.remaining_recipient_count

    SendCampaignJob.perform_now(c.id, resume: true)

    assert_equal %w[a c], @calls.map { it[0] }
    assert_equal [["a", "sent", nil], ["b", "failed", "unknown"], ["c", "sent", nil]], rows(c)
    assert_equal [2, 1], c.reload.stats.values_at("sent", "failed")
  end

  test "a run whose row was taken over doesn't send" do
    ses
    c = campaign
    render = CampaignRenderer.instance_method(:call)
    CampaignRenderer.define_method(:call) do
      Delivery.preparing.update_all(status: "sending")
      render.bind_call(self)
    end
    result = SesSender.send_bulk(campaign: c, subscribers: [@a])
    assert_equal [[], [@a]], [@calls, result.already_delivered]
  ensure
    CampaignRenderer.define_method(:call, render)
  end

  test "sequence: no answer moves the person on, and the step is never sent again" do
    ses { |_, _| NO_ANSWER if @calls.size == 1 }
    sequence = sequence_with("One", "Two")
    enrollment = sequence.enroll!(@a)
    travel 1.minute do
      SequenceStepSendJob.perform_now(enrollment.id, 0)
      assert_equal ["active", 1, 0], [enrollment.reload.state, enrollment.current_step, enrollment.attempts]
      SequenceStepSendJob.perform_now(enrollment.id, 1)
    end
    assert_equal 2, @calls.size
    assert_equal [["One", "unknown"], ["Two", nil]], @a.deliveries.order(:id).map { [it.sequence_step.subject, it.failure_kind] }
    assert_equal "completed", enrollment.reload.state
  end

  test "sequence: a worker killed during the send moves on, one killed before it sends" do
    ses
    {"sending" => 0, "preparing" => 1}.each do |status, sends|
      @calls.clear
      sequence = sequence_with("One", "Two")
      enrollment = sequence.enroll!(@a)
      sequence.steps.first.campaign.deliveries.create!(subscriber: @a, status: status)
      travel(1.minute) { SequenceStepSendJob.perform_now(enrollment.id, 0) }
      assert_equal [sends, 1], [@calls.size, enrollment.reload.current_step], status
      assert_equal 0, @a.deliveries.in_progress.count
    end
  end

  test "sequence: turned away waits an hour without using an attempt, refused uses one and keeps the earlier action waiting" do
    sequence = sequence_with("One", "Two", action_trigger: "click", action_exit: true)
    ses
    enrollment = sequence.enroll!(@a)
    travel(1.minute) { SequenceStepSendJob.perform_now(enrollment.id, 0) }

    ses { TOO_FAST }
    travel 2.minutes do
      SequenceStepSendJob.perform_now(enrollment.id, 1)
      assert_equal [1, 0, 1.hour.from_now], [enrollment.reload.current_step, enrollment.attempts, enrollment.next_send_at]
      assert_equal 1, @a.deliveries.count
    end

    ses { "MessageRejected" }
    travel 63.minutes do
      SequenceStepSendJob.perform_now(enrollment.id, 1)
      assert_equal [1, 1, 0], [enrollment.reload.current_step, enrollment.attempts, enrollment.pending_action_step]
    end
  end

  test "a test send gives up quickly and says why" do
    ses { TOO_FAST }
    post test_send_account_campaign_url(campaign)
    assert_equal [1, 2], @waits
    assert_includes flash[:alert], "sending too fast"
  end

  test "rows that aren't finished don't count as sent, failed or a break in a bounce streak" do
    c = campaign
    c.deliveries.create!(subscriber: @a, status: "preparing")
    c.deliveries.create!(subscriber: @b, status: "sending")
    assert_equal [0, 0, 0], c.delivery_stats.values_at(:sent, :failed, :unconfirmed)

    Suppression::SOFT_BOUNCE_THRESHOLD.times do
      Delivery.create!(campaign: campaign, subscriber: @a, status: "bounced", bounce_type: "Transient",
        ses_message_id: SecureRandom.hex, sent_at: 1.day.ago, bounced_at: 1.day.ago)
    end
    assert Suppression.suppress_after_repeated_soft_bounces(team: @team, subscriber: @a)
  end

  # Makes every write that creates a Delivery fail like a busy database, for
  # as long as the block says so.
  def busy_database_when(&busy)
    Delivery.define_singleton_method(:create!) do |**attributes|
      raise ActiveRecord::StatementTimeout, "database is locked" if busy.call(attributes[:subscriber].email[0])
      super(**attributes)
    end
  end

  def database_is_fine = Delivery.singleton_class.remove_method(:create!)

  test "no row, no email: a busy database stops the send, and it carries on without mailing anyone twice" do
    ses
    busy_database_when { |name| name == "b" }
    c = campaign
    SendCampaignJob.perform_now(c.id)

    assert_equal %w[a], @calls.map { it[0] }
    assert_equal [1, 1], @waits
    assert_equal ["failed", true, SesSender::NOT_RECORDED], [c.reload.status, c.resume_at.present?, c.stats["blocked_reason"]]

    database_is_fine
    travel(6.minutes) { ScheduledCampaignDispatchJob.perform_now }
    assert_equal %w[a b c], @calls.map { it[0] }
    assert_equal ["sent", 3], [c.reload.status, c.stats["sent"]]
  ensure
    database_is_fine if Delivery.singleton_methods(false).include?(:create!)
  end

  test "a database that's busy for a moment doesn't stop the send" do
    ses
    tries = 0
    busy_database_when { |name| name == "a" && (tries += 1) == 1 }
    c = campaign
    SendCampaignJob.perform_now(c.id)
    assert_equal [%w[a b c], "sent"], [@calls.map { it[0] }, c.reload.status]
  ensure
    database_is_fine
  end

  test "someone deleted while the send runs is left out and the rest go" do
    ses
    c = campaign
    Subscriber.where(id: @a.id).delete_all
    result = SesSender.send_bulk(campaign: c, subscribers: [@a, @b])
    assert_equal [%w[b], [@a], nil], [@calls.map { it[0] }, result.failed.map { it[:subscriber] }, result.refusal]
  end

  test "sequence: no row, no email, and the person waits without losing an attempt" do
    ses
    busy_database_when { true }
    enrollment = sequence_with("One").enroll!(@a)
    travel(1.minute) { SequenceStepSendJob.perform_now(enrollment.id, 0) }
    assert_equal [0, "active", 0, 0], [@calls.size, enrollment.reload.state, enrollment.current_step, enrollment.attempts]
  ensure
    database_is_fine
  end

  test "a worker killed while it waits to try again leaves the person for the next run" do
    ses { TOO_FAST }
    SesSender.define_singleton_method(:pause) { |_| raise Interrupt }
    c = campaign
    assert_raises(Interrupt) { SendCampaignJob.perform_now(c.id) }
    assert_equal [["a", "preparing", nil]], rows(c)

    ses
    c.update_columns(status: "sending", updated_at: 1.hour.ago)
    c.deliveries.update_all(created_at: 1.hour.ago)
    SendCampaignJob.perform_now(c.id, resume: true)
    assert_equal [["a", "sent", nil], ["b", "sent", nil], ["c", "sent", nil]], rows(c)
  end

  test "a row another run takes during the wait isn't sent by this one" do
    ses { |_, try| TOO_FAST if try == 1 }
    SesSender.define_singleton_method(:pause) { |_| Delivery.preparing.update_all(status: "sending") }
    result = SesSender.send_bulk(campaign: campaign, subscribers: [@a])
    assert_equal [1, [@a]], [@calls.size, result.already_delivered]
  end

  test "SES stops answering: the send stops after three and the rest get it later" do
    %w[d e f].each { |n| @team.subscribers.create!(email: "#{n}@example.com", external_id: n, subscribed: true) }
    ses { NO_ANSWER }
    c = campaign
    SendCampaignJob.perform_now(c.id)
    assert_equal %w[a b c], @calls.map { it[0] }
    assert_equal ["failed", true, 3], [c.reload.status, c.resume_at.present?, c.delivery_stats[:unconfirmed]]
    assert_equal SesSender::NOT_ANSWERING, c.stats["blocked_reason"]

    ses
    @calls.clear
    travel(6.minutes) { ScheduledCampaignDispatchJob.perform_now }
    assert_equal %w[d e f], @calls.map { it[0] }
    assert_equal ["sent", 3, 3], [c.reload.status, *c.stats.values_at("sent", "failed")]
  end

  test "sequence: SES stops answering, so the people after the first three wait" do
    d, e = %w[d e].map { |n| @team.subscribers.create!(email: "#{n}@example.com", external_id: n, subscribed: true) }
    ses { NO_ANSWER }
    sequence = sequence_with("One", "Two")
    enrollments = [@a, @b, @c, d, e].map { sequence.enroll!(it) }
    travel(1.minute) { enrollments.each { SequenceStepSendJob.perform_now(it.id, 0) } }
    assert_equal [3, [1, 1, 1, 0, 0]], [@calls.size, enrollments.map { it.reload.current_step }]
    assert_equal SesSender::NOT_ANSWERING, sequence.steps.first.sending_blocked_reason

    ses
    travel(62.minutes) { enrollments.last(2).each { SequenceStepSendJob.perform_now(it.id, 0) } }
    assert_equal [1, 1], enrollments.last(2).map { it.reload.current_step }
    assert_nil sequence.steps.first.reload.sending_blocked_reason
  end

  test "sequence: something failing after SES took the email doesn't send it again" do
    ses
    sequence = sequence_with("One", "Two", sent_tag: "got-one")
    enrollment = sequence.enroll!(@a)
    bump = SequenceStepSendJob.instance_method(:bump_last_contacted!)
    SequenceStepSendJob.define_method(:bump_last_contacted!) { |*| raise ActiveRecord::StatementTimeout, "database is locked" }
    travel(1.minute) do
      assert_raises(ActiveRecord::StatementTimeout) { SequenceStepSendJob.perform_now(enrollment.id, 0) }
    end
    SequenceStepSendJob.define_method(:bump_last_contacted!, bump)
    assert_equal [1, 0], [@calls.size, enrollment.reload.current_step]

    travel(20.minutes) { SequenceStepSendJob.perform_now(enrollment.id, 0) }
    assert_equal [1, 1], [@calls.size, enrollment.reload.current_step]
    assert_includes @a.reload.tags, "got-one"
  ensure
    SequenceStepSendJob.define_method(:bump_last_contacted!, bump)
    SequenceStepSendJob.send(:private, :bump_last_contacted!)
  end

  # Before this change a row was "sent" from the start, with no message id
  # until SES answered.
  test "sequence: an older row counts, but one from an earlier enrollment doesn't" do
    ses
    {1.minute => 0, -1.day => 1}.each do |age, sends|
      @calls.clear
      sequence = sequence_with("One", "Two")
      enrollment = sequence.enroll!(@a)
      sequence.steps.first.campaign.deliveries.create!(subscriber: @a, status: "sent", created_at: enrollment.enrolled_at + age)
      travel(2.minutes) { SequenceStepSendJob.perform_now(enrollment.id, 0) }
      assert_equal [sends, 1], [@calls.size, enrollment.reload.current_step]
    end
  end

  test "sequence: a step removed while SES refuses doesn't point the person's action at the wrong step" do
    sequence = sequence_with("One", "Two", "Three", action_trigger: "click", action_exit: true)
    ses
    enrollment = sequence.enroll!(@a)
    travel(1.minute) { SequenceStepSendJob.perform_now(enrollment.id, 0) }
    assert_equal 0, enrollment.reload.pending_action_step
    ses do
      Sequence.find(sequence.id).steps.first.destroy!
      "MessageRejected"
    end
    travel(2.minutes) { SequenceStepSendJob.perform_now(enrollment.id, 1) }
    assert_equal [0, nil, 1], [enrollment.reload.current_step, enrollment.pending_action_step, enrollment.attempts]
  end

  def template_campaign(**attributes)
    template = @team.email_templates.create!(name: "T", mjml_body: "<mjml><mj-body><mj-section><mj-column><mj-text>Hi#{EMAIL_FOOTER}</mj-text></mj-column></mj-section></mj-body></mjml>")
    [campaign(plain_text_only: false, body_markdown: nil, email_template: template, **attributes), template]
  end

  test "changing the template, sender or segment keeps a stopped send from carrying on by itself" do
    segment = @team.segments.create!(name: "All", definition: {"predicate" => "subscribed = 1"})
    ses { TOO_FAST }
    c, template = template_campaign(segment: segment)
    [
      -> { template.update!(mjml_body: template.mjml_body.sub("Hi", "Half finished")) },
      -> { @sender.update!(name: "Someone else") },
      -> { segment.update!(predicate: "subscribed = 0") }
    ].each do |change|
      c.update_columns(status: "failed", resume_at: 5.minutes.from_now)
      @sender.update!(ses_status: "pending")
      assert c.reload.resume_at
      change.call
      assert_nil c.reload.resume_at
    end
  end

  test "a send that carries on by itself keeps its template and sender" do
    c, template = template_campaign
    c.update_columns(status: "failed", resume_at: 5.minutes.from_now)
    assert_not template.destroy
    assert_not @sender.destroy
    c.cancel_resume!
    assert template.destroy
    assert @sender.destroy
  end

  test "a stopped send that lost its template or sender says so and mails nobody" do
    ses
    {template: CampaignSendCheck::NO_TEMPLATE, sender: CampaignSendCheck::NO_SENDER}.each do |part, message|
      c, _ = template_campaign
      c.update_columns(:status => "failed", :resume_at => 1.minute.ago, ((part == :template) ? :email_template_id : :sender_address_id) => nil)
      ScheduledCampaignDispatchJob.perform_now
      assert_equal ["failed", nil, message], [c.reload.status, c.resume_at, c.stats["blocked_reason"]]
    end
    assert_empty @calls
  end

  test "a stopped send that is no longer valid isn't tried every minute" do
    ses
    c = campaign
    c.update_columns(status: "failed", resume_at: 1.minute.ago, subject: "")
    ScheduledCampaignDispatchJob.perform_now
    assert_equal ["failed", nil, []], [c.reload.status, c.resume_at, @calls]
    assert_match(/Subject/, c.stats["blocked_reason"])
  end

  test "a failed campaign put back to draft still knows who was being mailed" do
    ses
    c = campaign
    c.deliveries.create!(subscriber: @a, status: "sending")
    c.deliveries.create!(subscriber: @b, status: "preparing")
    SendCampaignJob.perform_now(c.id)
    assert_equal %w[b c], @calls.map { it[0] }
    assert_equal ["a", "failed", "unknown"], rows(c).first
    assert_equal [2, 1], c.reload.stats.values_at("sent", "failed")
  end

  test "a new AWS account's unverified recipient waits while the rest go, an unverified sender stops the send" do
    ses { |email, _| NOT_VERIFIED.call(email) if email == "a@example.com" }
    c = campaign
    SendCampaignJob.perform_now(c.id)
    assert_equal [["b", "sent", nil], ["c", "sent", nil]], rows(c)
    assert_equal ["failed", nil, SesSender::SANDBOX, 0], [c.reload.status, c.resume_at, *c.stats.values_at("blocked_reason", "failed")]
    ses
    @calls.clear
    SendCampaignJob.perform_now(c.id, resume: true)
    assert_equal [%w[a], "sent", 3], [@calls.map { it[0] }, c.reload.status, c.stats["sent"]]

    @calls.clear
    ses { NOT_VERIFIED.call("Sender <From@example.com>") }
    c = campaign
    SendCampaignJob.perform_now(c.id)
    assert_equal [1, "failed", 0], [@calls.size, c.reload.status, c.deliveries.count]
  end

  test "the Don't resume button keeps a stopped send stopped" do
    ses { TOO_FAST }
    c = campaign
    SendCampaignJob.perform_now(c.id)
    get account_campaign_url(c)
    assert_select "form[action='#{cancel_resume_account_campaign_path(c)}'] button", "Don't resume by itself"

    post cancel_resume_account_campaign_url(c)
    assert_nil c.reload.resume_at
    ses
    @calls.clear
    travel(1.hour) { ScheduledCampaignDispatchJob.perform_now }
    assert_empty @calls
    get account_campaign_url(c)
    assert_select "form[action='#{cancel_resume_account_campaign_path(c)}']", 0
    assert_select "form[action='#{resume_send_account_campaign_path(c)}']"

    c.update_columns(status: "sending", resume_at: 1.minute.from_now)
    post cancel_resume_account_campaign_url(c)
    assert_match(/nothing to cancel/, flash[:alert])

    other = create(:onboarded_user)
    c.update_columns(status: "failed")
    sign_in other
    post cancel_resume_account_campaign_url(c)
    assert c.reload.resume_at
  end

  test "a stuck email compiler stops the send once instead of failing each person" do
    ses
    c = campaign
    render = CampaignRenderer.instance_method(:call)
    renders = 0
    CampaignRenderer.define_method(:call) do
      # The first one is the check before the send starts.
      ((renders += 1) == 1) ? render.bind_call(self) : raise(EmailBlocks::Worker::Unavailable, "took too long")
    end
    SendCampaignJob.perform_now(c.id)
    assert_equal [2, 0, "failed", true], [renders, c.deliveries.count, c.reload.status, c.resume_at.present?]
    assert_equal CampaignSendCheck::COMPILER_DOWN, c.stats["blocked_reason"]

    CampaignRenderer.define_method(:call, render)
    travel(6.minutes) { ScheduledCampaignDispatchJob.perform_now }
    assert_equal ["sent", %w[a b c]], [c.reload.status, @calls.map { it[0] }]
  ensure
    CampaignRenderer.define_method(:call, render)
  end

  # Swaps a method for the length of the block. The block given as `with` gets
  # the original, already bound, and then the arguments.
  def replacing(owner, name, with:)
    original = owner.instance_method(name)
    owner.define_method(name) { |*args, **options, &block| with.call(original.bind(self), *args, **options, &block) }
    yield
  ensure
    owner.define_method(name, original)
  end

  def six_people = %w[d e f].each { |n| @team.subscribers.create!(email: "#{n}@example.com", external_id: n, subscribed: true) }

  NOT_VERIFIED = ->(address) do
    context = Seahorse::Client::RequestContext.new
    context.http_response.status_code = 400
    Aws::SESV2::Errors::MessageRejected.new(context,
      "Email address is not verified. The following identities failed the check in region US-EAST-1: #{address}")
  end

  test "a change made while the campaign is sending keeps it from carrying on by itself" do
    segment = @team.segments.create!(name: "All", definition: {"predicate" => "subscribed = 1"})
    {
      template: ->(c) { EmailTemplate.find(c.email_template_id).then { it.update!(mjml_body: it.mjml_body.sub("Hi", "Half finished")) } },
      sender: ->(_) { SenderAddress.find(@sender.id).update!(name: SecureRandom.hex(4)) },
      segment: ->(_) { Segment.find(segment.id).update!(predicate: "subscribed != 0") },
      nothing: ->(_) {}
    }.each do |part, change|
      @calls.clear
      c, _ = template_campaign(segment: segment)
      ses do |email, _|
        change.call(c) if email == "a@example.com"
        TOO_FAST if email == "b@example.com"
      end
      SendCampaignJob.perform_now(c.id)
      assert_equal ["failed", part == :nothing], [c.reload.status, c.resume_at.present?], part
      assert_equal part != :nothing, c.stats["blocked_reason"].include?(SendCampaignJob::CHANGED), part
    end
  end

  test "who a campaign goes to and who it's from can't change while it's sending" do
    c = campaign
    segment = @team.segments.create!(name: "All", definition: {"predicate" => "subscribed = 1"})
    other = @team.sender_addresses.create!(email: "other@example.com", name: "Other", verified: true, ses_status: "verified")
    c.update_columns(status: "sending")
    assert_not c.update(segment: segment)
    assert_not c.reload.update(sender_address: other)
    c.update_columns(status: "failed")
    assert c.reload.update(sender_address: other)
  end

  test "a new AWS account that can only mail verified addresses stops the send, and everyone gets it once it's approved" do
    six_people
    {campaign => 3, campaign(all_subscribers_confirmed: false, segment: @team.segments.create!(name: "A", definition: {"predicate" => "email IS NOT NULL AND external_id = 'a'"})) => 1}.each do |c, tries|
      @calls.clear
      ses { |email, _| NOT_VERIFIED.call(email) }
      SendCampaignJob.perform_now(c.id)
      assert_equal [tries, "failed", nil, 0], [@calls.size, c.reload.status, c.resume_at, c.deliveries.count]
      assert_equal [SesSender::SANDBOX, 0, 0], c.stats.values_at("blocked_reason", "sent", "failed")

      ses
      SendCampaignJob.perform_now(c.id, resume: true)
      assert_equal ["sent", c.audience.count], [c.reload.status, c.stats["sent"]]
    end

    ses { |email, _| NOT_VERIFIED.call(email) }
    preview = SesSender.send_bulk(campaign: campaign, subscribers: [@team.subscribers.new(email: "me@example.com")])
    assert_match(/me@example.com/, preview.failed.first[:error])
  end

  test "sequence: a new AWS account's unverified people wait without losing an attempt" do
    ses { |email, _| NOT_VERIFIED.call(email) }
    sequence = sequence_with("One")
    enrollment = sequence.enroll!(@a)
    travel(1.minute) { SequenceStepSendJob.perform_now(enrollment.id, 0) }
    assert_equal ["active", 0, 0], [enrollment.reload.state, enrollment.current_step, enrollment.attempts]
    assert_equal SesSender::SANDBOX, sequence.steps.first.sending_blocked_reason
  end

  test "a database that stays busy at any write stops the send, and it carries on without mailing anyone twice" do
    ses
    busy = ->(*, **) { raise ActiveRecord::StatementTimeout, "database is locked" }
    writes = {
      [MarketingSendGap, :claim] => busy,
      [SendCampaignJob, :bump_last_contacted!] => busy,
      [MarketingSendGap, :release] => busy,
      [Delivery, :start_sending!] => busy,
      [Campaign, :update_column] => busy,
      [Campaign, :update!] => ->(original, **changes) { (changes[:status] == "sent") ? busy.call : original.call(**changes) }
    }
    writes.each do |(owner, name), with|
      @calls.clear
      c = campaign
      replacing(owner, name, with: with) do
        SendCampaignJob.perform_now(c.id)
      rescue ActiveRecord::StatementTimeout
        # Reported, unless SesSender stopped the send itself.
      end
      assert_equal ["failed", true, SesSender::NOT_RECORDED], [c.reload.status, c.resume_at.present?, c.stats["blocked_reason"]], name

      travel(6.minutes) { ScheduledCampaignDispatchJob.perform_now }
      assert_equal [%w[a b c], "sent", 3, 0], [@calls.map { it[0] }, c.reload.status, *c.stats.values_at("sent", "failed")], name
    end
  ensure
    SendCampaignJob.send(:private, :bump_last_contacted!)
  end

  test "a busy database halfway through a batch still counts the people already mailed" do
    ses
    c = campaign
    busy_for_b = ->(original) { (original.receiver.subscriber_id == @b.id) ? raise(ActiveRecord::StatementTimeout, "locked") : original.call }
    replacing(Delivery, :start_sending!, with: busy_for_b) { SendCampaignJob.perform_now(c.id) }
    assert_equal [%w[a], "failed", 1, 1], [@calls.map { it[0] }, c.reload.status, c.stats["sent"], @a.reload.times_contacted]
    assert_equal [["a", "sent", nil]], rows(c)
  end

  test "a finish that is busy for a moment counts the unconfirmed once" do
    ses
    c = campaign
    tries = 0
    lost_id = ->(original, attributes) do
      raise ActiveRecord::StatementTimeout, "locked" if attributes[:status] == "sent" && attributes[:ses_message_id] && original.receiver.subscriber_id == @b.id
      original.call(attributes)
    end
    busy_once = ->(original, **changes) do
      raise ActiveRecord::StatementTimeout, "locked" if changes[:status] == "sent" && (tries += 1) == 1
      original.call(**changes)
    end
    replacing(Delivery, :update_columns, with: lost_id) do
      replacing(Campaign, :update!, with: busy_once) { SendCampaignJob.perform_now(c.id) }
    end
    assert_equal [2, "sent", 2, 1], [tries, c.reload.status, *c.stats.values_at("sent", "failed")]
    assert_equal ["b", "failed", "unknown"], rows(c).second
  end

  test "someone SES turned away whose row can't be removed still gets the email later" do
    ses { |email, _| NOT_VERIFIED.call(email) }
    c = campaign
    replacing(Delivery, :destroy!, with: ->(*) { raise ActiveRecord::StatementTimeout, "locked" }) { SendCampaignJob.perform_now(c.id) }
    assert_equal ["failed", 3], [c.reload.status, c.deliveries.preparing.count]
    ses
    @calls.clear
    travel(1.minute) { SendCampaignJob.perform_now(c.id, resume: true) }
    assert_equal [%w[a b c], "sent"], [@calls.map { it[0] }, c.reload.status]
  end

  test "counts come from the rows when some couldn't be saved" do
    ses { |email, _| {"b@example.com" => TOO_FAST, "c@example.com" => "MessageRejected"}[email] }
    busy_for = ->(names) do
      ->(original, attributes) do
        raise ActiveRecord::StatementTimeout, "locked" if attributes[:status].in?(%w[sent failed]) && names.include?(original.receiver.subscriber.email[0])
        original.call(attributes)
      end
    end
    c = campaign
    replacing(Delivery, :update_columns, with: busy_for.call(%w[a])) { SendCampaignJob.perform_now(c.id) }
    ses { |email, _| "MessageRejected" if email == "c@example.com" }
    replacing(Delivery, :update_columns, with: busy_for.call(%w[c])) { SendCampaignJob.perform_now(c.id, resume: true) }
    assert_equal [["a", "failed", "unknown"], ["b", "sent", nil], ["c", "failed", "unknown"]], rows(c)
    assert_equal ["sent", 1, 2], [c.reload.status, *c.stats.values_at("sent", "failed")]

    # The same, but the second run saves everything.
    ses { |email, _| TOO_FAST if email == "b@example.com" }
    c = campaign
    replacing(Delivery, :update_columns, with: busy_for.call(%w[a])) { SendCampaignJob.perform_now(c.id) }
    assert_equal 1, c.reload.stats["sent"]
    ses
    SendCampaignJob.perform_now(c.id, resume: true)
    assert_equal ["sent", 2, 1], [c.reload.status, *c.stats.values_at("sent", "failed")]
  end

  test "a stalled run that wakes up leaves the campaign to the run that took over" do
    d = @team.subscribers.create!(email: "d@example.com", external_id: "d", subscribed: true)
    {
      {status: "sending"} => ["sending", nil],
      {status: "failed", resume_at: 1.minute.ago.floor} => ["failed", 1.minute.ago.floor]
    }.each do |others, expected|
      @calls.clear
      c = campaign
      ses do |email, _|
        next unless email == "c@example.com"
        c.deliveries.create!(subscriber: d, status: "preparing")
        c.class.where(id: c.id).update_all(sending_job_id: "another", stats: {"sent" => 3}, **others)
      end
      SendCampaignJob.perform_now(c.id)
      assert_equal [expected.first, expected.last&.to_i, {"sent" => 3}], [c.reload.status, c.resume_at&.to_i, c.stats]
      assert_equal ["d", "preparing", nil], rows(c).last

      c.update_columns(status: "failed", resume_at: 1.minute.ago)
      ScheduledCampaignDispatchJob.perform_now
      assert_equal [%w[a b c d], "sent"], [@calls.map { it[0] }, c.reload.status]
    end
  end

  # The stalled run woke up after the takeover and is still building c's email
  # when the run that took over reaches the end of the list.
  test "a run that finishes leaves a stalled run's unsent row, so that run can still send it" do
    c = campaign
    live = nil
    ses do |email, _|
      live = c.deliveries.create!(subscriber: @c, status: "preparing") if email == "a@example.com"
      nil
    end
    SendCampaignJob.perform_now(c.id)

    assert_equal ["sent", %w[a b]], [c.reload.status, @calls.map { it[0] }]
    assert live.start_sending!, "c's row is gone, so the stalled run skips c and nobody mails them"
  end

  test "a stalled run that breaks leaves the campaign to the run that took over" do
    ses do
      Campaign.update_all(sending_job_id: "another")
      nil
    end
    [ActiveRecord::StatementTimeout, ArgumentError].each do |error|
      c = campaign
      replacing(SendCampaignJob, :bump_last_contacted!, with: ->(*) { raise error, "broken" }) do
        assert_raises(error) { SendCampaignJob.perform_now(c.id) }
      end
      assert_equal ["sending", nil], [c.reload.status, c.resume_at]
    end
  ensure
    SendCampaignJob.send(:private, :bump_last_contacted!)
  end

  test "people the sandbox turned away aren't lost when the send stops for another reason" do
    ses { |email, _| (email == "c@example.com") ? TOO_FAST : NOT_VERIFIED.call(email) }
    c = campaign
    SendCampaignJob.perform_now(c.id)
    assert_equal ["failed", true, 0], [c.reload.status, c.resume_at.present?, c.deliveries.count]
    # Nobody was mailed, so nobody has to wait for the next marketing email.
    assert_equal [nil], Subscriber.where(id: [@a, @b, @c]).distinct.pluck(:last_marketing_sent_at)
    ses
    @calls.clear
    travel(6.minutes) { ScheduledCampaignDispatchJob.perform_now }
    assert_equal [%w[a b c], "sent"], [@calls.map { it[0] }, c.reload.status]
  end

  TOO_MUCH = {"n" => 200_000}
  TOO_DEEP = {"bio" => "#{"<div>" * 300}Hi#{"</div>" * 300}"}

  test "one person's own details fail only their email, whatever else happens to the send" do
    six_people
    d, _, f = %w[d e f].map { |n| @team.subscribers.find_by!(external_id: n) }
    template = @team.email_templates.create!(name: "T", mjml_body: "<mjml><mj-body><mj-section><mj-column><mj-text>{{ bio | raw }}{% for i in (1..n) %}.{% endfor %}#{EMAIL_FOOTER}</mj-text></mj-column></mj-section></mj-body></mjml>")
    # Three in a row, around someone SES turns away.
    @b.update!(custom_attributes: TOO_MUCH)
    [@c, d, f].each { |person| person.update!(custom_attributes: TOO_DEEP) }
    c = campaign(plain_text_only: false, body_markdown: nil, email_template: template)

    ses { |email, _| TOO_FAST if email == "e@example.com" }
    SendCampaignJob.perform_now(c.id)
    assert_equal %w[a e], @calls.map { it[0] }.uniq
    assert_equal ["failed", true, [1, 3]], [c.reload.status, c.resume_at.present?, c.stats.values_at("sent", "failed")]
    assert_equal "Amazon SES said we're sending too fast for this account.", c.stats["blocked_reason"]

    ses
    @calls.clear
    travel(6.minutes) { ScheduledCampaignDispatchJob.perform_now }
    assert_equal [%w[e], "sent", nil], [@calls.map { it[0] }, c.reload.status, c.resume_at]
    assert_equal [2, 4], c.stats.values_at("sent", "failed")
    assert_equal %w[b c d f], rows(c).select { it[1..] == ["failed", "not_rendered"] }.map(&:first)
  end

  # The compiler, except that an email with SLOW in it takes too long and one
  # with DIED in it ends Node. Gives the number of builds for no real person.
  # `trouble` gets each email's MJML first, and may return an error to raise.
  def compiling(trouble = nil)
    call = EmailBlocks::Compiler.method(:call)
    placeholders = 0
    EmailBlocks::Compiler.define_singleton_method(:call) do |request, **options|
      placeholders += 1 if request[:mjml].include?("Preview Recipient")
      error = trouble&.call(request[:mjml]) and raise error
      raise EmailBlocks::Worker::TooSlow if request[:mjml].include?("SLOW")
      raise EmailBlocks::Worker::Died, "it stopped" if request[:mjml].include?("DIED")
      call.call(request, **options)
    end
    yield -> { placeholders }
  ensure
    EmailBlocks::Compiler.define_singleton_method(:call, call)
  end

  # Each is what one person's own details can do to the compiler.
  HARD_TO_BUILD = {
    "too large" => {"note" => "x" * 180_000},
    "too slow" => {"note" => "SLOW"},
    "ends Node" => {"note" => "DIED"}
  }.freeze

  def template_with(text)
    @team.email_templates.create!(name: "T", mjml_body: "<mjml><mj-body><mj-section><mj-column><mj-text>{{name}} #{text}#{EMAIL_FOOTER_MJML}</mj-text></mj-column></mj-section>{{body}}</mj-body></mjml>")
  end

  HARD_TO_BUILD.each do |what, details|
    test "one person's email being #{what} fails only theirs, and a resume carries on past them" do
      six_people
      d, e = %w[d e].map { |n| @team.subscribers.find_by!(external_id: n) }
      # The first person too, so the check before the send meets one.
      [@a, @c, d].each { |person| person.update!(custom_attributes: details) }
      c = campaign(plain_text_only: false, body_markdown: nil, email_template: template_with("{{note}}" * 7))
      ses { |email, _| TOO_FAST if email == "e@example.com" }
      compiling do |placeholders|
        SendCampaignJob.perform_now(c.id)
        assert_equal [%w[b e], "failed", [1, 3]], [@calls.map { it[0] }.uniq, c.reload.status, c.stats.values_at("sent", "failed")]
        # Once in the check before the send and once in the batch.
        assert_equal 2, placeholders.call, "built again for each such person" if what == "too large"
        # One more turns out that way before it carries on.
        e.update!(custom_attributes: details)
        ses
        @calls.clear
        travel(6.minutes) { ScheduledCampaignDispatchJob.perform_now }
      end
      assert_equal [%w[f], "sent", nil, [2, 4]], [@calls.map { it[0] }, c.reload.status, c.resume_at, c.stats.values_at("sent", "failed")]
      assert_equal %w[a c d e], rows(c).select { it[1..] == ["failed", "not_rendered"] }.map(&:first)
    end

    test "sequence: one person's email being #{what} uses their attempt and doesn't hold the step for others" do
      ses
      @a.update!(custom_attributes: details)
      sequence = sequence_with("One", "Two", email_template: template_with("{{note}}" * 7))
      one, two = [@a, @b].map { sequence.enroll!(it) }
      compiling { travel(1.minute) { [one, two].each { SequenceStepSendJob.perform_now(it.id, 0) } } }
      assert_equal [%w[b], 1, 1], [@calls.map { it[0] }, one.reload.attempts, two.reload.current_step]
      assert_nil sequence.steps.first.reload.sending_blocked_reason
    end
  end

  {"Node starts to die" => EmailBlocks::Worker::Died, "the server gets too slow" => EmailBlocks::Worker::TooSlow}.each do |what, error|
    test "#{what} after one person's email was too large: the send stops, and a resume mails everyone else once" do
      six_people
      @b.update!(custom_attributes: HARD_TO_BUILD["too large"])
      c = campaign(plain_text_only: false, body_markdown: nil, email_template: template_with("{{note}}" * 7))
      ses
      # From the third accepted email on, nothing compiles.
      compiling(->(_) { error if @calls.size >= 3 }) { SendCampaignJob.perform_now(c.id) }
      assert_equal [%w[a c d], "failed", [3, 1]], [@calls.map { it[0] }, c.reload.status, c.stats.values_at("sent", "failed")]
      assert_equal %w[a b c d], rows(c).map(&:first), "someone healthy was given up on"
      assert_equal error == EmailBlocks::Worker::Died, c.resume_at.present?

      SendCampaignJob.perform_now(c.id, resume: true)
      assert_equal [%w[a c d e f], "sent", [5, 1]], [@calls.map { it[0] }, c.reload.status, c.stats.values_at("sent", "failed")]
    end

    test "#{what} for a moment: nobody is given up on" do
      c = campaign(plain_text_only: false, body_markdown: nil, email_template: template_with(""))
      ses
      failures = 0
      compiling(->(_) { error if @calls.size == 1 && (failures += 1) == 1 }) { SendCampaignJob.perform_now(c.id) }
      assert_equal [%w[a b c], "sent", 0], [@calls.map { it[0] }, c.reload.status, c.stats["failed"]]
    end
  end

  test "what was found for a too slow email or a dead Node isn't used for a too large one" do
    ses
    [@a, @b, @c].zip(["too slow", "ends Node", "too large"]) { |person, what| person.update!(custom_attributes: HARD_TO_BUILD[what]) }
    c = campaign(plain_text_only: false, body_markdown: nil, email_template: template_with("{{note}}" * 7))
    compiling do |placeholders|
      result = SesSender.send_bulk(campaign: c, subscribers: [@a, @b])
      before = placeholders.call
      assert_equal [@a, @b], result.failed.pluck(:subscriber)
      c.deliveries.destroy_all
      result = SesSender.send_bulk(campaign: c, subscribers: [@a, @b, @c])
      assert_equal [@a, @b, @c], result.failed.pluck(:subscriber)
      assert_equal before + 1, placeholders.call - before
    end
  end

  test "an email that is too slow for everyone stops the send, and waits for its author" do
    ses
    template = template_with("SLOW")
    c = campaign(plain_text_only: false, body_markdown: nil, email_template: template)
    message = EmailBlocks::Worker::TooSlow.new.message
    compiling do
      SendCampaignJob.perform_now(c.id)
      assert_equal ["draft", message], [c.reload.status, c.unscheduled_reason]
      result = SesSender.send_bulk(campaign: c, subscribers: [@a, @b])
      assert_equal [[@a, @b], message, false, 0], [result.refused, result.refusal, result.retry_later, c.deliveries.count]

      sequence = sequence_with("One", email_template: template)
      one = sequence.enroll!(@a)
      travel(1.minute) { SequenceStepSendJob.perform_now(one.id, 0) }
      assert_equal ["active", 0, message], [one.reload.state, one.attempts, sequence.steps.first.reload.sending_blocked_reason]
    end
    assert_empty @calls
  end

  test "a compiler that keeps ending for everyone counts as down, so the send carries on by itself" do
    ses
    c = campaign(plain_text_only: false, body_markdown: nil, email_template: template_with("DIED"))
    compiling { SendCampaignJob.perform_now(c.id) }
    assert_equal ["failed", true, 0], [c.reload.status, c.resume_at.present?, c.deliveries.count]
    assert_equal CampaignSendCheck::COMPILER_DOWN, c.stats["blocked_reason"]
  end

  test "one person's own details between SES's missing answers don't hide that it's down" do
    six_people
    @b.update!(custom_attributes: TOO_MUCH)
    c = campaign(body_markdown: "{% for i in (1..n) %}.{% endfor %}#{EMAIL_FOOTER}")
    ses { NO_ANSWER }
    SendCampaignJob.perform_now(c.id)
    assert_equal [%w[a c d], "failed", true], [@calls.map { it[0] }, c.reload.status, c.resume_at.present?]
    assert_equal SesSender::NOT_ANSWERING, c.stats["blocked_reason"]
  end

  test "sequence: one person's own details don't hold the step for others" do
    ses
    @a.update!(custom_attributes: TOO_MUCH)
    sequence = sequence_with("One", "Two")
    sequence.steps.first.update!(body_markdown: "{% for i in (1..n) %}.{% endfor %}#{EMAIL_FOOTER}")
    one, two = [@a, @b].map { sequence.enroll!(it) }
    travel(1.minute) { [one, two].each { SequenceStepSendJob.perform_now(it.id, 0) } }
    assert_equal [%w[b], 1, 1], [@calls.map { it[0] }, one.reload.attempts, two.reload.current_step]
    assert_nil sequence.steps.first.reload.sending_blocked_reason
  end

  test "sequence: a click before an interrupted send is picked up again still counts" do
    ses
    sequence = sequence_with("One", "Two", action_trigger: "click", action_exit: true)
    enrollment = sequence.enroll!(@a)
    replacing(SequenceStepSendJob, :bump_last_contacted!, with: ->(*) { raise ActiveRecord::StatementTimeout, "locked" }) do
      travel(1.minute) do
        assert_raises(ActiveRecord::StatementTimeout) { SequenceStepSendJob.perform_now(enrollment.id, 0) }
      end
    end
    delivery = sequence.steps.first.campaign.deliveries.sole
    ClickEvent.create!(delivery: delivery, clicked_at: 5.minutes.from_now, url: "https://example.com", honeypot: false, automated: false)

    travel(20.minutes) { SequenceStepSendJob.perform_now(enrollment.id, 0) }
    assert_equal 0, enrollment.reload.pending_action_step
    travel(25.minutes) { SequenceStepSendJob.perform_now(enrollment.id, 1) }
    assert_equal [1, "exited", "clicked"], [@calls.size, enrollment.reload.state, enrollment.exit_reason]
  ensure
    SequenceStepSendJob.send(:private, :bump_last_contacted!)
  end

  test "resuming doesn't count the same double address again" do
    @team.subscribers.create!(email: "A@example.com", external_id: "a2", subscribed: true)
    ses { |email, _| TOO_FAST if email == "b@example.com" }
    c = campaign
    SendCampaignJob.perform_now(c.id)
    ses
    2.times do
      SendCampaignJob.perform_now(c.id, resume: true)
      assert_equal ["sent", 1, 3], [c.reload.status, *c.stats.values_at("duplicates", "sent")]
      c.update_columns(status: "failed")
    end
  end

  test "the email compiler being down when a send carries on makes it wait longer" do
    ses
    c = campaign
    c.update_columns(status: "failed", resume_at: 1.minute.ago, stats: c.stats.merge("automatic_resumes" => 1))
    original = CampaignSendCheck.method(:blocks_problem)
    CampaignSendCheck.define_singleton_method(:blocks_problem) { |_| CampaignSendCheck::COMPILER_DOWN }
    freeze_time do
      ScheduledCampaignDispatchJob.perform_now
      assert_equal ["failed", 15.minutes.from_now, 2], [c.reload.status, c.resume_at, c.stats["automatic_resumes"]]
      assert_equal CampaignSendCheck::COMPILER_DOWN, c.stats["blocked_reason"]
      # Another run has it by now.
      c.update_columns(status: "sending")
      SendCampaignJob.new.send(:refuse_send, c, CampaignSendCheck::COMPILER_DOWN, resume: true, from_scheduler: true)
      assert_equal "sending", c.reload.status
    end
  ensure
    CampaignSendCheck.define_singleton_method(:blocks_problem, original)
  end

  test "someone deleted just before they'd be skipped doesn't stop the send" do
    ses
    @team.update!(marketing_send_gap_hours: 24)
    @a.update_columns(last_marketing_sent_at: 1.hour.ago)
    @b.update_columns(last_marketing_sent_at: 1.hour.ago)
    c = campaign
    delete_after = ->(original, *args, **options) { original.call(*args, **options).tap { Subscriber.where(id: @a.id).delete_all } }
    replacing(MarketingSendGap, :claim, with: delete_after) { SendCampaignJob.perform_now(c.id) }
    assert_equal ["sent", 1, 1], [c.reload.status, *c.stats.values_at("sent", "gap_skipped")]
  end

  test "someone who may only look can't keep a send from carrying on" do
    c = campaign
    c.update_columns(status: "failed", resume_at: 5.minutes.from_now)
    reader = create(:onboarded_user)
    create(:membership, team: @team, user: reader, role_ids: [])
    reader.update!(current_team: @team)
    sign_in reader
    get account_campaign_url(c)
    assert_response :success
    assert_select "form[action='#{cancel_resume_account_campaign_path(c)}']", 0
    post cancel_resume_account_campaign_url(c)
    assert c.reload.resume_at
  end
end
