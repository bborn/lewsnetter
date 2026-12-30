require "test_helper"

class Webhooks::Ses::SnsControllerTest < ActionDispatch::IntegrationTest
  setup do
    # Existing tests were written before SNS signature verification was
    # required. Skip verification for THIS suite only — the signature gate
    # itself has dedicated tests in
    # Webhooks::Ses::SnsSignatureVerificationTest below.
    Webhooks::Ses::SnsController.skip_signature_verification = true

    @team = create(:team)
    @bounce_topic = "arn:aws:sns:us-east-1:123:bounce"
    @complaint_topic = "arn:aws:sns:us-east-1:123:complaint"

    @team.create_ses_configuration!(
      region: "us-east-1",
      encrypted_access_key_id: "AKIATEST",
      encrypted_secret_access_key: "secret",
      sns_bounce_topic_arn: @bounce_topic,
      sns_complaint_topic_arn: @complaint_topic,
      status: "verified"
    )

    @subscriber = @team.subscribers.create!(
      email: "victim@example.com", external_id: "v1", subscribed: true
    )
  end

  teardown do
    Webhooks::Ses::SnsController.skip_signature_verification = false
  end

  test "permanent bounce unsubscribes the matching subscriber" do
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "notificationType" => "Bounce",
        "bounce" => {
          "bounceType" => "Permanent",
          "bouncedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    @subscriber.reload
    assert_equal false, @subscriber.subscribed
    assert_not_nil @subscriber.bounced_at
  end

  test "transient bounce does not unsubscribe" do
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "notificationType" => "Bounce",
        "bounce" => {
          "bounceType" => "Transient",
          "bouncedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    @subscriber.reload
    assert_equal true, @subscriber.subscribed
    assert_nil @subscriber.bounced_at
  end

  test "complaint unsubscribes and records complained_at" do
    payload = {
      "Type" => "Notification",
      "TopicArn" => @complaint_topic,
      "Message" => {
        "notificationType" => "Complaint",
        "complaint" => {
          "complainedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    @subscriber.reload
    assert_equal false, @subscriber.subscribed
    assert_not_nil @subscriber.complained_at
  end

  test "unknown topic ARN is ignored without erroring" do
    payload = {
      "Type" => "Notification",
      "TopicArn" => "arn:aws:sns:us-east-1:999:unknown",
      "Message" => {
        "notificationType" => "Bounce",
        "bounce" => {
          "bounceType" => "Permanent",
          "bouncedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    @subscriber.reload
    assert_equal true, @subscriber.subscribed
  end

  test "SubscriptionConfirmation returns 200 (subscribe URL is not actually fetched here)" do
    payload = {
      "Type" => "SubscriptionConfirmation",
      "TopicArn" => @bounce_topic,
      "SubscribeURL" => "http://example.invalid/confirm-token"
    }

    # Net::HTTP will fail to resolve example.invalid; the controller swallows
    # the error and still returns 200.
    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok
  end

  test "malformed JSON body returns 400" do
    post "/webhooks/ses/sns", params: "not json at all", headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :bad_request
  end

  test "unknown payload type returns 400" do
    payload = {"Type" => "Mystery", "TopicArn" => @bounce_topic}
    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :bad_request
  end

  test "Event Publishing shape (eventType) — permanent bounce unsubscribes the subscriber" do
    # SES configuration set → SNS event destinations emit `eventType`,
    # not `notificationType`. This is the shape that hits production.
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "eventType" => "Bounce",
        "mail" => {"destination" => ["victim@example.com"]},
        "bounce" => {
          "bounceType" => "Permanent",
          "bouncedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    @subscriber.reload
    assert_equal false, @subscriber.subscribed
    assert_not_nil @subscriber.bounced_at
  end

  test "Event Publishing shape — Reject unsubscribes recipients listed in mail.destination" do
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "eventType" => "Reject",
        "mail" => {"destination" => ["victim@example.com"]},
        "reject" => {"reason" => "Bad content"}
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    @subscriber.reload
    assert_equal false, @subscriber.subscribed
    assert_not_nil @subscriber.bounced_at
  end

  # ----- Delivery-row updates (per-recipient stats) -----

  def make_delivery(ses_message_id:, status: "sent", **extras)
    sender = @team.sender_addresses.create!(
      email: "from-#{ses_message_id}@example.com", verified: true, ses_status: "verified"
    )
    campaign = @team.campaigns.create!(
      sender_address: sender,
      subject: "S",
      body_markdown: "Hi",
      status: "sent"
    )
    Delivery.create!(
      campaign: campaign,
      subscriber: @subscriber,
      ses_message_id: ses_message_id,
      sent_at: 1.minute.ago,
      status: status,
      **extras
    )
  end

  test "Event Publishing Bounce updates the matching Delivery row" do
    delivery = make_delivery(ses_message_id: "msg-bounce-1")
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "eventType" => "Bounce",
        "mail" => {"messageId" => "msg-bounce-1", "destination" => ["victim@example.com"]},
        "bounce" => {
          "bounceType" => "Permanent",
          "bouncedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    delivery.reload
    assert_equal "bounced", delivery.status
    assert_not_nil delivery.bounced_at
    assert_equal "Permanent", delivery.bounce_type
  end

  def soft_bounce_payload(message_id, sub_type: "MailboxFull")
    {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "eventType" => "Bounce",
        "mail" => {"messageId" => message_id, "destination" => ["victim@example.com"]},
        "bounce" => {
          "bounceType" => "Transient",
          "bounceSubType" => sub_type,
          "bouncedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }
  end

  def post_sns(payload)
    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok
  end

  test "Bounce stores bounceType and bounceSubType separately" do
    delivery = make_delivery(ses_message_id: "msg-sub-1")
    post_sns(soft_bounce_payload("msg-sub-1", sub_type: "MailboxFull"))

    delivery.reload
    assert_equal "Transient", delivery.bounce_type
    assert_equal "MailboxFull", delivery.bounce_subtype
  end

  test "a single soft bounce does not suppress the address" do
    make_delivery(ses_message_id: "msg-one-soft")
    post_sns(soft_bounce_payload("msg-one-soft"))

    assert_nil @team.suppressions.find_by(email: "victim@example.com")
    assert @subscriber.reload.subscribed
  end

  test "soft bounces on three consecutive campaigns suppress the address as repeated_soft_bounce" do
    3.times do |i|
      make_delivery(ses_message_id: "msg-streak-#{i}", sent_at: (3 - i).days.ago)
      post_sns(soft_bounce_payload("msg-streak-#{i}"))
    end

    row = @team.suppressions.find_by(email: "victim@example.com")
    assert_not_nil row
    assert_equal "repeated_soft_bounce", row.reason
    assert_equal "MailboxFull", row.source
  end

  test "an automatic reply counts as delivered, never as a bounce" do
    delivery = make_delivery(ses_message_id: "msg-away")
    2.times { post_sns(soft_bounce_payload("msg-away", sub_type: "AutoReply")) }

    delivery.reload
    assert_equal "delivered", delivery.status
    assert delivery.delivered_at
    assert_nil delivery.bounced_at
    assert_nil delivery.bounce_type
    assert_nil delivery.bounce_subtype
    stats = delivery.campaign.delivery_stats
    assert_equal [1, 0], stats.values_at(:delivered, :bounced)
  end

  test "an automatic reply doesn't undo what came before it" do
    bounced = make_delivery(ses_message_id: "msg-away-late")
    post_sns(soft_bounce_payload("msg-away-late"))
    post_sns(soft_bounce_payload("msg-away-late", sub_type: "AutoReply"))
    assert_equal ["bounced", "MailboxFull"], bounced.reload.values_at(:status, :bounce_subtype)
  end

  test "somebody whose automatic reply is always on is never suppressed" do
    5.times do |i|
      make_delivery(ses_message_id: "msg-away-#{i}", sent_at: (6 - i).days.ago)
      post_sns(soft_bounce_payload("msg-away-#{i}", sub_type: "AutoReply"))
    end
    assert_empty @team.suppressions
  end

  test "an automatic reply breaks a soft-bounce streak" do
    %w[MailboxFull MailboxFull AutoReply MailboxFull MailboxFull].each_with_index do |sub_type, i|
      make_delivery(ses_message_id: "msg-mixed-#{i}", sent_at: (6 - i).days.ago)
      post_sns(soft_bounce_payload("msg-mixed-#{i}", sub_type: sub_type))
    end
    assert_empty @team.suppressions
  end

  test "a row an older release kept as an automatic reply isn't a soft bounce" do
    2.times { |i| make_delivery(ses_message_id: "msg-old-#{i}", sent_at: (4 - i).days.ago, status: "bounced", bounced_at: 1.day.ago, bounce_type: "Transient", bounce_subtype: "AutoReply") }
    make_delivery(ses_message_id: "msg-old-2")
    post_sns(soft_bounce_payload("msg-old-2"))
    assert_empty @team.suppressions
  end

  test "an open between soft bounces resets the streak" do
    make_delivery(ses_message_id: "msg-gap-0", sent_at: 4.days.ago)
    post_sns(soft_bounce_payload("msg-gap-0"))
    make_delivery(ses_message_id: "msg-gap-1", sent_at: 3.days.ago,
      delivered_at: 3.days.ago, opened_at: 2.days.ago, status: "delivered")
    make_delivery(ses_message_id: "msg-gap-2", sent_at: 2.days.ago)
    post_sns(soft_bounce_payload("msg-gap-2"))
    make_delivery(ses_message_id: "msg-gap-3", sent_at: 1.day.ago)
    post_sns(soft_bounce_payload("msg-gap-3"))

    assert_nil @team.suppressions.find_by(email: "victim@example.com"),
      "only two soft bounces since the last open; must not suppress"
  end

  # Three soft bounces in a row, with something done to the middle one's
  # delivery first. True when the address is suppressed after the last.
  def suppressed_after_streak?(name)
    3.times do |i|
      delivery = make_delivery(ses_message_id: "msg-#{name}-#{i}", sent_at: (4 - i).days.ago)
      yield delivery if i == 1
      post_sns(soft_bounce_payload("msg-#{name}-#{i}"))
    end
    @team.suppressions.exists?(email: "victim@example.com")
  end

  BROWSER = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

  def click(delivery, user_agent: BROWSER, **options)
    get tracking_click_path(token: delivery.signed_click_token(url: "https://example.com/offer", **options)), headers: {"User-Agent" => user_agent}
  end

  test "a scanner's click doesn't break a soft-bounce streak" do
    assert suppressed_after_streak?("scanner") { |delivery|
      click(delivery, user_agent: "python-requests/2.31")
      assert delivery.reload.clicked_at
      assert_equal [true], delivery.click_events.pluck(:automated)
    }
  end

  test "a hit on the hidden link doesn't break a soft-bounce streak, or the clicks around it" do
    assert suppressed_after_streak?("hidden") { |delivery|
      click(delivery)
      click(delivery, honeypot: true)
      assert delivery.reload.clicked_at
      assert_equal %w[honeypot honeypot_burst], delivery.click_events.pluck(:automated_reason).sort
    }
  end

  test "a person's click breaks a soft-bounce streak, also after a scanner's" do
    assert_not suppressed_after_streak?("person") { |delivery|
      click(delivery, user_agent: "python-requests/2.31")
      click(delivery)
      assert_equal [false, true], delivery.click_events.pluck(:automated).sort_by(&:to_s)
    }
  end

  test "a click from before click events were kept breaks a soft-bounce streak" do
    assert_not suppressed_after_streak?("old") { |delivery| delivery.update!(clicked_at: 2.days.ago) }
  end

  test "the clicks of a streak are looked up together" do
    3.times { |i| make_delivery(ses_message_id: "msg-q-#{i}", sent_at: (4 - i).days.ago, bounce_type: "Transient", status: "bounced") }
    @subscriber.deliveries.each { |delivery| click(delivery, user_agent: "python-requests/2.31") }
    queries = []
    count = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?('FROM "click_events"') }
    ActiveSupport::Notifications.subscribed(count, "sql.active_record") do
      assert Suppression.suppress_after_repeated_soft_bounces(team: @team, subscriber: @subscriber)
    end
    assert_equal 1, queries.size, queries.join("\n")
  end

  test "a campaign skipped for the send gap doesn't break a soft-bounce streak" do
    make_delivery(ses_message_id: "msg-skip-0", sent_at: 4.days.ago)
    post_sns(soft_bounce_payload("msg-skip-0"))
    make_delivery(ses_message_id: "msg-skip-1", sent_at: 3.days.ago)
    post_sns(soft_bounce_payload("msg-skip-1"))
    make_delivery(ses_message_id: nil, sent_at: nil, status: "skipped")
    make_delivery(ses_message_id: "msg-skip-2", sent_at: 1.day.ago)
    post_sns(soft_bounce_payload("msg-skip-2"))

    assert_equal "repeated_soft_bounce", @team.suppressions.find_by(email: "victim@example.com")&.reason
  end

  test "Event Publishing Complaint updates the matching Delivery row" do
    delivery = make_delivery(ses_message_id: "msg-complaint-1")
    payload = {
      "Type" => "Notification",
      "TopicArn" => @complaint_topic,
      "Message" => {
        "eventType" => "Complaint",
        "mail" => {"messageId" => "msg-complaint-1"},
        "complaint" => {
          "complainedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    delivery.reload
    assert_equal "complained", delivery.status
    assert_not_nil delivery.complained_at
  end

  test "Event Publishing Delivery promotes a sent Delivery row to delivered" do
    delivery = make_delivery(ses_message_id: "msg-deliv-1")
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "eventType" => "Delivery",
        "mail" => {"messageId" => "msg-deliv-1"},
        "delivery" => {"timestamp" => Time.current.iso8601}
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    delivery.reload
    assert_equal "delivered", delivery.status
    assert_not_nil delivery.delivered_at
  end

  test "replaying the same Delivery event keeps the original delivery time" do
    delivery = make_delivery(ses_message_id: "msg-replayed-delivery")
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "eventType" => "Delivery",
        "mail" => {"messageId" => delivery.ses_message_id},
        "delivery" => {"timestamp" => Time.current.iso8601}
      }.to_json
    }

    post_sns(payload)
    first_delivery_time = delivery.reload.delivered_at
    assert_not_nil first_delivery_time

    travel 1.hour do
      post_sns(payload)
      assert_equal first_delivery_time, delivery.reload.delivered_at
      assert_equal "delivered", delivery.status
    end
  end

  test "Delivery event arriving after Bounce does NOT clobber the bounced status" do
    delivery = make_delivery(ses_message_id: "msg-late-deliv", status: "bounced", bounced_at: 1.minute.ago)
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "eventType" => "Delivery",
        "mail" => {"messageId" => "msg-late-deliv"},
        "delivery" => {"timestamp" => Time.current.iso8601}
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    delivery.reload
    assert_equal "bounced", delivery.status, "status must remain bounced after a late Delivery event"
    assert_not_nil delivery.delivered_at, "but delivered_at should still be stamped"
  end

  test "replaying the same permanent Bounce keeps the original bounce times" do
    delivery = make_delivery(ses_message_id: "msg-replayed-bounce")
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "eventType" => "Bounce",
        "mail" => {"messageId" => delivery.ses_message_id},
        "bounce" => {
          "bounceType" => "Permanent",
          "bounceSubType" => "General",
          "bouncedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    post_sns(payload)
    first_delivery_bounce = delivery.reload.bounced_at
    first_subscriber_bounce = @subscriber.reload.bounced_at
    assert_not_nil first_delivery_bounce
    assert_not_nil first_subscriber_bounce

    travel 1.hour do
      post_sns(payload)
      assert_equal first_delivery_bounce, delivery.reload.bounced_at
      assert_equal first_subscriber_bounce, @subscriber.reload.bounced_at
      assert_equal "bounced", delivery.status
    end
  end

  test "replaying the same Complaint keeps the original complaint times" do
    delivery = make_delivery(ses_message_id: "msg-replayed-complaint")
    payload = {
      "Type" => "Notification",
      "TopicArn" => @complaint_topic,
      "Message" => {
        "eventType" => "Complaint",
        "mail" => {"messageId" => delivery.ses_message_id},
        "complaint" => {
          "complainedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    post_sns(payload)
    first_delivery_complaint = delivery.reload.complained_at
    first_subscriber_complaint = @subscriber.reload.complained_at
    assert_not_nil first_delivery_complaint
    assert_not_nil first_subscriber_complaint

    travel 1.hour do
      post_sns(payload)
      assert_equal first_delivery_complaint, delivery.reload.complained_at
      assert_equal first_subscriber_complaint, @subscriber.reload.complained_at
      assert_equal "complained", delivery.status
    end
  end

  test "a permanent Bounce on a later delivery moves the subscriber's bounce time" do
    @subscriber.update!(subscribed: true, bounced_at: 30.days.ago)
    delivery = make_delivery(ses_message_id: "msg-second-bounce")

    post_sns(bounce_payload(delivery.ses_message_id, "Permanent"))

    assert_in_delta Time.current, @subscriber.reload.bounced_at, 5
    assert_equal false, @subscriber.subscribed
  end

  test "a permanent Bounce after a soft one on the same delivery stamps the subscriber" do
    delivery = make_delivery(ses_message_id: "msg-soft-then-hard")

    post_sns(bounce_payload(delivery.ses_message_id, "Transient"))
    assert_nil @subscriber.reload.bounced_at

    travel 1.hour do
      post_sns(bounce_payload(delivery.ses_message_id, "Permanent"))
      assert_in_delta Time.current, @subscriber.reload.bounced_at, 5
      assert_equal "Permanent", delivery.reload.bounce_type
    end
  end

  test "a Complaint on a later delivery moves the subscriber's complaint time" do
    @subscriber.update!(subscribed: true, complained_at: 30.days.ago)
    delivery = make_delivery(ses_message_id: "msg-second-complaint")
    payload = {
      "Type" => "Notification",
      "TopicArn" => @complaint_topic,
      "Message" => {
        "eventType" => "Complaint",
        "mail" => {"messageId" => delivery.ses_message_id},
        "complaint" => {"complainedRecipients" => [{"emailAddress" => "victim@example.com"}]}
      }.to_json
    }

    post_sns(payload)

    assert_in_delta Time.current, @subscriber.reload.complained_at, 5
    assert_equal false, @subscriber.subscribed
  end

  def bounce_payload(message_id, bounce_type)
    {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "eventType" => "Bounce",
        "mail" => {"messageId" => message_id},
        "bounce" => {
          "bounceType" => bounce_type,
          "bouncedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }
  end

  test "Event Publishing Reject marks the Delivery row failed with the reason" do
    delivery = make_delivery(ses_message_id: "msg-reject-1")
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "eventType" => "Reject",
        "mail" => {"messageId" => "msg-reject-1", "destination" => ["victim@example.com"]},
        "reject" => {"reason" => "Bad content"}
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    delivery.reload
    assert_equal "failed", delivery.status
    assert_includes delivery.error_message, "Bad content"
  end

  test "replaying the same Reject keeps the subscriber's original bounce time" do
    delivery = make_delivery(ses_message_id: "msg-replayed-reject")
    payload = reject_payload(delivery.ses_message_id)

    post_sns(payload)
    first_bounce = @subscriber.reload.bounced_at
    assert_not_nil first_bounce

    travel 1.hour do
      post_sns(payload)
      assert_equal first_bounce, @subscriber.reload.bounced_at
      assert_equal "failed", delivery.reload.status
    end
  end

  test "a Reject on a later delivery moves the subscriber's bounce time" do
    @subscriber.update!(subscribed: true, bounced_at: 30.days.ago)
    delivery = make_delivery(ses_message_id: "msg-second-reject")

    post_sns(reject_payload(delivery.ses_message_id))

    assert_in_delta Time.current, @subscriber.reload.bounced_at, 5
  end

  def reject_payload(message_id)
    {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "eventType" => "Reject",
        "mail" => {"messageId" => message_id, "destination" => ["victim@example.com"]},
        "reject" => {"reason" => "Bad content"}
      }.to_json
    }
  end

  test "bounce with unknown message_id still updates the subscriber and 200s" do
    # No matching delivery row at all — webhook still flips the subscriber.
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "eventType" => "Bounce",
        "mail" => {"messageId" => "msg-from-before-rollout"},
        "bounce" => {
          "bounceType" => "Permanent",
          "bouncedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    @subscriber.reload
    assert_equal false, @subscriber.subscribed
    assert_not_nil @subscriber.bounced_at
  end

  # ----- Suppression auto-add -----

  test "permanent bounce adds a Suppression row for the team" do
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "eventType" => "Bounce",
        "mail" => {"destination" => ["victim@example.com"]},
        "bounce" => {
          "bounceType" => "Permanent",
          "bounceSubType" => "General",
          "bouncedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    assert_difference -> { @team.suppressions.count }, 1 do
      post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    end
    assert_response :ok

    row = @team.suppressions.find_by(email: "victim@example.com")
    assert_not_nil row
    assert_equal "hard_bounce", row.reason
    assert_equal "General", row.source
  end

  test "transient bounce does NOT add a Suppression row" do
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "notificationType" => "Bounce",
        "bounce" => {
          "bounceType" => "Transient",
          "bouncedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    assert_no_difference -> { @team.suppressions.count } do
      post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    end
    assert_response :ok
  end

  test "complaint adds a Suppression row tagged with feedback type" do
    payload = {
      "Type" => "Notification",
      "TopicArn" => @complaint_topic,
      "Message" => {
        "eventType" => "Complaint",
        "mail" => {"messageId" => "msg-c"},
        "complaint" => {
          "complaintFeedbackType" => "abuse",
          "complainedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    assert_difference -> { @team.suppressions.count }, 1 do
      post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    end
    assert_response :ok

    row = @team.suppressions.find_by(email: "victim@example.com")
    assert_equal "complaint", row.reason
    assert_equal "abuse", row.source
  end

  test "repeat bounce events do not create duplicate Suppression rows" do
    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "notificationType" => "Bounce",
        "bounce" => {
          "bounceType" => "Permanent",
          "bouncedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    assert_no_difference -> { @team.suppressions.count } do
      post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
      assert_response :ok
    end
  end

  def post_event(message)
    post_sns("Type" => "Notification", "TopicArn" => @bounce_topic, "Message" => message.to_json)
  end

  # Rows from before emails were lowercased still hold the case they were typed in.
  test "a bounce, complaint or reject finds a subscriber stored with capitals" do
    {
      "Bounce" => {bounce: {bounceType: "Permanent", bouncedRecipients: [{emailAddress: "Victim@Example.com"}]}},
      "Complaint" => {complaint: {complainedRecipients: [{emailAddress: "Victim@Example.com"}]}},
      "Reject" => {reject: {reason: "Bad content"}, mail: {destination: ["Victim@Example.com"]}}
    }.each do |type, message|
      store_legacy_email(@subscriber, "Victim@Example.com")
      @subscriber.update!(subscribed: true)

      post_event(message.merge(eventType: type))

      assert_equal false, @subscriber.reload.subscribed, type
    end
  end

  test "an event spelling the address differently finds the subscriber the message went to" do
    make_delivery(ses_message_id: "msg-case")

    ["Victim@Example.com", " Victim@Example.com "].each do |stored|
      store_legacy_email(@subscriber, stored)
      @subscriber.update!(subscribed: true, complained_at: nil)

      post_event(eventType: "Complaint", mail: {messageId: "msg-case"},
        complaint: {complainedRecipients: [{emailAddress: "victim@example.com"}]})

      assert_equal false, @subscriber.reload.subscribed, stored.inspect
      assert_not_nil @subscriber.complained_at
    end
  end

  test "an address other than the one the message went to leaves that subscriber alone" do
    make_delivery(ses_message_id: "msg-other")

    post_event(eventType: "Complaint", mail: {messageId: "msg-other"},
      complaint: {complainedRecipients: [{emailAddress: "someone-else@example.com"}]})

    assert_equal true, @subscriber.reload.subscribed
  end

  test "every row sharing the address is unsubscribed" do
    copies = [
      @team.subscribers.create!(email: "victim@example.com", external_id: "v2", subscribed: true),
      create_legacy_subscriber(@team, "Victim@Example.com", external_id: "v3", subscribed: true)
    ]

    post_event(eventType: "Bounce", bounce: {bounceType: "Permanent", bouncedRecipients: [{emailAddress: "Victim@Example.com"}]})

    assert_equal [false], [@subscriber, *copies].map { it.reload.subscribed }.uniq
  end

  test "repeated soft bounces suppress an address stored with capitals" do
    store_legacy_email(@subscriber, "Victim@Example.com")
    3.times do |i|
      make_delivery(ses_message_id: "msg-cap-#{i}", sent_at: (3 - i).days.ago)
      post_sns(soft_bounce_payload("msg-cap-#{i}"))
    end

    assert_equal "repeated_soft_bounce", @team.suppressions.find_by!(email: "victim@example.com").reason
  end

  test "a message id from another team's send doesn't reach that team's subscriber" do
    other_team = create(:team)
    outsider = create_legacy_subscriber(other_team, "Victim@Example.com", external_id: "o1", subscribed: true)
    template = other_team.email_templates.create!(name: "T", mjml_body: "<mjml></mjml>")
    campaign = other_team.campaigns.create!(subject: "Other", email_template: template, status: "sent")
    Delivery.create!(campaign: campaign, subscriber: outsider, ses_message_id: "msg-theirs", status: "sent")

    post_event(eventType: "Complaint", mail: {messageId: "msg-theirs"},
      complaint: {complainedRecipients: [{emailAddress: "Victim@Example.com"}]})

    assert_equal true, outsider.reload.subscribed
  end

  test "cross-tenant routing — a bounce on team A's topic does not unsubscribe team B's subscriber" do
    other_team = create(:team)
    other_team.subscribers.create!(email: "victim@example.com", external_id: "ov", subscribed: true)

    payload = {
      "Type" => "Notification",
      "TopicArn" => @bounce_topic,
      "Message" => {
        "notificationType" => "Bounce",
        "bounce" => {
          "bounceType" => "Permanent",
          "bouncedRecipients" => [{"emailAddress" => "victim@example.com"}]
        }
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    other = other_team.subscribers.find_by(email: "victim@example.com")
    assert_equal true, other.subscribed, "Other team's subscriber must not be affected"
  end

  # ----- One topic ARN on several teams (a shared AWS account, or a team
  # that typed in another team's ARN) -----

  def share_topic_with_other_team
    other_team = create(:team)
    other_team.create_ses_configuration!(
      region: "us-east-1", encrypted_access_key_id: "AKIAOTHER", encrypted_secret_access_key: "secret",
      sns_bounce_topic_arn: @bounce_topic, status: "verified"
    )
    other_team
  end

  def complaint_about(email, message_id)
    post "/webhooks/ses/sns", params: {
      "Type" => "Notification", "TopicArn" => @bounce_topic,
      "Message" => {
        eventType: "Complaint", mail: {messageId: message_id},
        complaint: {complainedRecipients: [{emailAddress: email}]}
      }.to_json
    }.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok
  end

  test "an event on a shared topic goes to the team that sent the message" do
    first_team = @team
    second_team = share_topic_with_other_team
    second_subscriber = second_team.subscribers.create!(email: "victim@example.com", external_id: "s2", subscribed: true)

    [[second_team, second_subscriber, first_team], [first_team, @subscriber, second_team]].each do |sender, recipient, bystander|
      template = sender.email_templates.create!(name: "T", mjml_body: "<mjml></mjml>")
      campaign = sender.campaigns.create!(subject: "S", email_template: template, status: "sent")
      delivery = Delivery.create!(campaign: campaign, subscriber: recipient, ses_message_id: "shared-#{sender.id}", status: "sent")
      bystander_before = [bystander.suppressions.count, bystander.subscribers.pluck(:subscribed)]

      complaint_about("victim@example.com", delivery.ses_message_id)

      assert_equal "complained", delivery.reload.status
      assert_equal false, recipient.reload.subscribed
      assert_equal ["victim@example.com"], sender.suppressions.map(&:email)
      assert_equal bystander_before, [bystander.suppressions.count, bystander.subscribers.pluck(:subscribed)]
    end
  end

  test "a bounce of a form's confirmation email reaches the team that sent it, and closes a form that collects them" do
    second_team = share_topic_with_other_team
    form = second_team.signup_forms.create!(name: "F", headline: "F")
    form.update_columns(status: "published", published_at: 1.hour.ago)
    signups = 6.times.map do |n|
      form.signups.create!(team: second_team, email: "p#{n}@example.com", state: "waiting", confirmation_sent_at: Time.current, ses_message_id: "form-#{n}")
    end

    signups.each_with_index do |signup, n|
      assert_equal "published", form.reload.status
      post "/webhooks/ses/sns", params: {
        "Type" => "Notification", "TopicArn" => @bounce_topic,
        "Message" => {
          eventType: "Bounce", mail: {messageId: "form-#{n}"},
          bounce: {bounceType: "Permanent", bouncedRecipients: [{emailAddress: signup.email}]}
        }.to_json
      }.to_json, headers: {"CONTENT_TYPE" => "application/json"}
      assert signup.reload.confirmation_bounced_at
    end
    assert_equal ["closed", "bounces"], form.reload.values_at(:status, :closed_reason)
    assert_empty @team.suppressions
    assert_equal signups.map(&:email).sort, second_team.suppressions.map(&:email).sort
  end

  test "spam reports about a form's confirmation emails suppress the address and close the form" do
    second_team = share_topic_with_other_team
    form = second_team.signup_forms.create!(name: "F", headline: "F")
    form.update_columns(status: "published", published_at: 1.hour.ago)
    2.times do |n|
      form.signups.create!(team: second_team, email: "p#{n}@example.com", state: "waiting", confirmation_sent_at: Time.current, ses_message_id: "form-#{n}")
    end

    2.times { complaint_about("p0@example.com", "form-0") } # Amazon may say it twice
    assert_equal "published", form.reload.status
    complaint_about("p1@example.com", "form-1")
    assert_equal ["closed", "complaints"], form.reload.values_at(:status, :closed_reason)
    assert_equal %w[p0@example.com p1@example.com], second_team.suppressions.map(&:email).sort
    assert_empty @team.suppressions
  end

  test "an event on a shared topic about a message none of its teams sent is ignored" do
    second_team = share_topic_with_other_team
    outsider = create(:team)
    template = outsider.email_templates.create!(name: "T", mjml_body: "<mjml></mjml>")
    campaign = outsider.campaigns.create!(subject: "S", email_template: template, status: "sent")
    subscriber = outsider.subscribers.create!(email: "victim@example.com", external_id: "o1", subscribed: true)
    Delivery.create!(campaign: campaign, subscriber: subscriber, ses_message_id: "outsider-msg", status: "sent")
    Delivery.create!(campaign: @team.campaigns.create!(subject: "S", body_markdown: "Hi", status: "sent"),
      subscriber: @subscriber, ses_message_id: nil, status: "sent")

    ["outsider-msg", "unknown", nil].each { |message_id| complaint_about("victim@example.com", message_id) }

    assert_empty [@team, second_team, outsider].flat_map(&:suppressions)
    assert @subscriber.reload.subscribed
    assert subscriber.reload.subscribed
  end

  test "a subscription confirmation on a shared topic is confirmed once" do
    share_topic_with_other_team
    fetched = []
    asked = []
    later = Ses::FeedbackForwarding.method(:turn_off_later)
    Ses::FeedbackForwarding.define_singleton_method(:turn_off_later) { |team, **| asked << team }
    original = Net::HTTP.method(:get)
    Net::HTTP.define_singleton_method(:get) { |uri, *| fetched << uri.to_s }

    post "/webhooks/ses/sns", params: {
      "Type" => "SubscriptionConfirmation", "TopicArn" => @bounce_topic,
      "SubscribeURL" => "https://sns.us-east-1.amazonaws.com/confirm-token"
    }.to_json, headers: {"CONTENT_TYPE" => "application/json"}

    assert_response :ok
    assert_equal ["https://sns.us-east-1.amazonaws.com/confirm-token"], fetched
    # Each team's own copies of bounces by mail can stop now.
    assert_equal 2, asked.size
  ensure
    Ses::FeedbackForwarding.define_singleton_method(:turn_off_later, later)
    Net::HTTP.define_singleton_method(:get, original)
  end

  # ----- H2: cross-tenant Delivery row pollution ------------------------------

  test "H2 — bounce arriving on Team B's topic does NOT mutate Team A's Delivery row even if ses_message_id matches" do
    # Team A: legit delivery
    team_a_delivery = make_delivery(ses_message_id: "msg-shared-id", status: "sent")
    assert_equal "sent", team_a_delivery.reload.status

    # Team B sets up its own SNS topic (the malicious-tenant scenario).
    team_b = create(:team)
    bad_topic = "arn:aws:sns:us-east-1:999:b-bounce"
    team_b.create_ses_configuration!(
      region: "us-east-1",
      encrypted_access_key_id: "AKIATEST",
      encrypted_secret_access_key: "secret",
      sns_bounce_topic_arn: bad_topic,
      sns_complaint_topic_arn: "arn:aws:sns:us-east-1:999:b-complaint",
      status: "verified"
    )

    payload = {
      "Type" => "Notification",
      "TopicArn" => bad_topic, # ← Team B's topic
      "Message" => {
        "eventType" => "Bounce",
        "mail" => {"messageId" => "msg-shared-id", "destination" => ["whoever@example.com"]},
        "bounce" => {
          "bounceType" => "Permanent",
          "bouncedRecipients" => [{"emailAddress" => "whoever@example.com"}]
        }
      }.to_json
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :ok

    team_a_delivery.reload
    assert_equal "sent", team_a_delivery.status, "Team A's Delivery row MUST NOT be flipped to bounced via Team B's topic"
    assert_nil team_a_delivery.bounced_at, "bounced_at must remain unstamped"
    assert_nil team_a_delivery.bounce_subtype
  end
end

# Standalone suite for signature verification — keeps the bypass toggle
# isolated so an accidental missing teardown can't poison the rest of the
# suite into silently accepting unsigned payloads.
class Webhooks::Ses::SnsSignatureVerificationTest < ActionDispatch::IntegrationTest
  setup do
    @team = create(:team)
    @topic = "arn:aws:sns:us-east-1:123:bounce"
    @team.create_ses_configuration!(
      region: "us-east-1",
      encrypted_access_key_id: "AKIATEST",
      encrypted_secret_access_key: "secret",
      sns_bounce_topic_arn: @topic,
      sns_complaint_topic_arn: "arn:aws:sns:us-east-1:123:complaint",
      status: "verified"
    )
    @subscriber = @team.subscribers.create!(email: "v@example.com", external_id: "v1", subscribed: true)

    # Verification ON (the production default). No skip_signature_verification
    # toggle for this suite.
    Webhooks::Ses::SnsController.skip_signature_verification = false
  end

  test "an unsigned payload is rejected with 400 and has no side effects" do
    payload = {
      "Type" => "Notification",
      "TopicArn" => @topic,
      "Message" => {
        "eventType" => "Bounce",
        "mail" => {"destination" => ["v@example.com"]},
        "bounce" => {
          "bounceType" => "Permanent",
          "bouncedRecipients" => [{"emailAddress" => "v@example.com"}]
        }
      }.to_json
    }

    assert_no_difference -> { @team.suppressions.count } do
      post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    end
    assert_response :bad_request
    assert @subscriber.reload.subscribed, "subscriber must not be flipped when signature verification fails"
  end

  test "a payload with a bogus Signature value is rejected with 400" do
    payload = {
      "Type" => "Notification",
      "TopicArn" => @topic,
      "MessageId" => "1",
      "Timestamp" => Time.current.iso8601,
      "Message" => "{}",
      "SignatureVersion" => "1",
      "Signature" => Base64.strict_encode64("definitely not a real signature"),
      "SigningCertURL" => "https://sns.us-east-1.amazonaws.com/SimpleNotificationService-bogus.pem"
    }

    post "/webhooks/ses/sns", params: payload.to_json, headers: {"CONTENT_TYPE" => "application/json"}
    assert_response :bad_request
  end
end
