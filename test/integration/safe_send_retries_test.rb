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
end
