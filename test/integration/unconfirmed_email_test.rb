require "test_helper"
require "support/fake_ses"

# SES took an email but its answer got lost. The events SES sends about that
# email later say what became of it.
class UnconfirmedEmailTest < ActionDispatch::IntegrationTest
  include FakeSes
  include ActiveJob::TestHelper

  TOPIC = "arn:aws:sns:us-east-1:123:events"

  setup do
    @original_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    Webhooks::Ses::SnsController.skip_signature_verification = true
    @team.ses_configuration.update!(sns_bounce_topic_arn: TOPIC, sns_complaint_topic_arn: TOPIC, sns_delivery_topic_arn: TOPIC)
  end

  teardown do
    ActiveJob::Base.queue_adapter = @original_adapter
    Webhooks::Ses::SnsController.skip_signature_verification = false
  end

  test "a delivery event settles an email that got no answer" do
    campaign = send_with_a_unanswered
    assert_equal ["a", "failed", "unknown"], rows(campaign).first
    assert_equal 1, campaign.delivery_stats[:unconfirmed]

    assert_no_enqueued_jobs(only: DeliveryEventJob) { event "Delivery" }

    row = row_for(campaign)
    assert_equal ["delivered", nil, nil, "ses-a"], [row.status, row.failure_kind, row.error_message, row.ses_message_id]
    assert row.sent_at && row.delivered_at
    stats = campaign.delivery_stats
    assert_equal [3, 0, 0], stats.values_at(:sent, :failed, :unconfirmed)
    assert_equal %w[a@example.com b@example.com c@example.com], @calls.sort, "nobody is mailed again"
    get account_campaign_url(campaign)
    assert_select ".campaign-show-hero__subhead", text: /\ASent to 3 recipients/
    get account_team_campaigns_url(@team)
    assert_includes response.body, "3 sent"
    2.times { event "Delivery" }
    assert_equal [1, 1], [@a, @b].map { it.reload.times_contacted }
    assert_equal row.created_at, @a.last_contacted_at
  end

  test "someone the send already counted as contacted isn't counted twice" do
    row = in_flight
    @a.update!(times_contacted: 1, last_contacted_at: 1.second.from_now)
    travel(2.minutes) { event "Delivery", tags: tag(row) }
    assert_equal ["delivered", 1], [row.reload.status, @a.reload.times_contacted]
  end

  test "a sequence step's tag comes when the email is confirmed" do
    step = sequence_with("One", sent_tag: "got-one").steps.first
    row = step.campaign.deliveries.create!(subscriber: @a, status: "failed", failure_kind: "unknown")
    event "Delivery", tags: tag(row)
    assert_equal ["delivered", ["got-one"]], [row.reload.status, @a.reload.tags]
  end

  test "a bounce, a complaint and a reject settle it too" do
    {"Bounce" => ["bounced", nil, "Permanent"], "Complaint" => ["complained", nil, nil], "Reject" => ["failed", "refused", nil]}.each do |type, expected|
      @calls.clear
      @a.update!(subscribed: true)
      Suppression.delete_all
      campaign = send_with_a_unanswered

      event type, id: "ses-#{type}"

      row = row_for(campaign)
      assert_equal expected, [row.status, row.failure_kind, row.bounce_type], type
      assert_equal "ses-#{type}", row.ses_message_id
      refute @a.reload.subscribed, type
    end
  end

  # Order 1: the event comes while SesSender still waits, and then the answer.
  test "a delivery event that beats SES's answer waits, and then counts" do
    came_at = nil
    during = nil
    ses do |email, _|
      next unless email == @a.email
      event "Delivery", tags: tags_in_flight
      came_at = Time.current
      during = row_in_flight.attributes.slice("status", "ses_message_id", "delivered_at")
      {message_id: "ses-a"}
    end
    freeze_time do
      SendCampaignJob.perform_now((@campaign = campaign).id)
      assert_equal({"status" => "sending", "ses_message_id" => nil, "delivered_at" => nil}, during)
      assert_equal ["a", "sent", nil], rows(@campaign).first

      travel 2.minutes
      perform_enqueued_jobs(only: DeliveryEventJob)
      row = row_for(@campaign)
      assert_equal ["delivered", "ses-a", came_at], [row.status, row.ses_message_id, row.delivered_at]
    end
  end

  # Order 2: the event comes while SesSender still waits, and no answer does.
  test "a delivery event that comes before the connection drops waits, and then counts" do
    ses do |email, _|
      next unless email == @a.email
      event "Delivery", tags: tags_in_flight
      FakeSes::NO_ANSWER
    end
    SendCampaignJob.perform_now((@campaign = campaign).id)
    assert_equal ["a", "failed", "unknown"], rows(@campaign).first

    travel 2.minutes
    perform_enqueued_jobs(only: DeliveryEventJob)
    assert_equal ["delivered", nil, "ses-a"], row_for(@campaign).attributes.values_at("status", "failure_kind", "ses_message_id")
  end

  test "an automatic reply that beats SES's answer counts as delivered" do
    delivery = in_flight
    event "Bounce", tags: tag(delivery), bounce_type: "Transient", bounce_subtype: "AutoReply"
    travel 2.minutes
    perform_enqueued_jobs(only: DeliveryEventJob)
    assert_equal ["delivered", nil, nil], delivery.reload.attributes.values_at("status", "bounced_at", "bounce_type")
  end

  # Queued by an older release.
  test "a waiting job about an automatic reply counts as delivered" do
    delivery = in_flight
    travel 2.minutes
    DeliveryEventJob.perform_now(delivery.id, "ses-a", "Bounce", at: Time.current, bounce_type: "Transient", bounce_subtype: "AutoReply")
    assert_equal ["delivered", nil, nil], delivery.reload.attributes.values_at("status", "bounced_at", "bounce_type")
  end

  test "an event settles the email of a worker that died, and a late answer changes nothing" do
    delivery = in_flight
    event "Bounce", tags: tag(delivery)
    assert_equal "sending", delivery.reload.status
    assert_enqueued_jobs 1, only: DeliveryEventJob

    travel 2.minutes
    perform_enqueued_jobs(only: DeliveryEventJob)
    assert_equal ["bounced", "Permanent", "ses-a"], delivery.reload.attributes.values_at("status", "bounce_type", "ses_message_id")

    stale = Delivery.find(delivery.id)
    SesSender.send(:mark_delivery_failed, stale, "no answer", "unknown")
    SesSender.send(:finalize_sent_delivery, stale, ses_message_id: "ses-a")
    assert_equal 0, delivery.campaign.deliveries.in_progress.settle_interrupted!
    assert_equal "bounced", delivery.reload.status
  end

  test "every kind of event can wait, and two for one email both count" do
    {"Delivery" => ["delivered", nil], "Bounce" => ["bounced", nil], "Complaint" => ["complained", nil], "Reject" => ["failed", "refused"]}.each do |type, expected|
      row = in_flight
      event type, id: "ses-#{type}", tags: tag(row)
      event "Delivery", id: "ses-#{type}", tags: tag(row)
      travel 2.minutes
      perform_enqueued_jobs(only: DeliveryEventJob)
      assert_equal expected, row.reload.attributes.values_at("status", "failure_kind"), type
      assert row.delivered_at
    end
  end

  test "an event that waited doesn't replace a stronger one that came later" do
    {"Bounce" => ["bounced", "Permanent"], "Complaint" => ["complained", nil]}.each do |later, expected|
      row = in_flight
      event "Bounce", bounce_type: "Transient", tags: tag(row)
      SesSender.send(:finalize_sent_delivery, row, ses_message_id: "ses-a-#{later}")
      row.update_columns(ses_message_id: "ses-a")
      event later, tags: tag(row)
      travel 2.minutes
      perform_enqueued_jobs(only: DeliveryEventJob)
      assert_equal expected, row.reload.attributes.values_at("status", "bounce_type"), later
      row.update_columns(ses_message_id: "done-#{row.id}")
    end
  end

  test "a soft bounce that waited counts toward the limit" do
    rows = Array.new(Suppression::SOFT_BOUNCE_THRESHOLD) { in_flight }
    rows.each { |row| event "Bounce", id: "ses-#{row.id}", bounce_type: "Transient", tags: tag(row) }
    assert_empty @team.suppressions
    travel 2.minutes
    perform_enqueued_jobs(only: DeliveryEventJob)
    assert_equal ["repeated_soft_bounce"], @team.suppressions.pluck(:reason)
  end

  test "a database that is busy when the event comes only delays it" do
    row = unconfirmed
    confirm = Delivery.instance_method(:confirm_sent!)
    tries = 0
    Delivery.define_method(:confirm_sent!) do |id|
      ((tries += 1) < 3) ? raise(ActiveRecord::StatementTimeout, "locked") : confirm.bind_call(self, id)
    end
    event "Delivery", tags: tag(row)
    2.times { perform_enqueued_jobs(only: DeliveryEventJob) }
    assert_equal [3, "delivered"], [tries, row.reload.status]
  ensure
    Delivery.define_method(:confirm_sent!, confirm)
  end

  test "a campaign deleted meanwhile is no problem" do
    row = in_flight
    event "Delivery", tags: tag(row)
    row.campaign.destroy!
    assert_nothing_raised { perform_enqueued_jobs(only: DeliveryEventJob) }
  end

  test "an event about an email that is already settled changes nothing" do
    campaign = campaign()
    {"sent" => "other", "delivered" => "other", "bounced" => "other", "suppressed" => nil, "skipped" => nil, "preparing" => nil}.each do |status, message_id|
      row = campaign.deliveries.create!(subscriber: @a, status: status, ses_message_id: message_id)
      assert_no_changes(-> { row.reload.attributes }, status) { event "Delivery", tags: tag(row) }
      row.destroy!
    end
    %w[refused not_rendered].push(nil).each do |kind|
      row = campaign.deliveries.create!(subscriber: @a, status: "failed", failure_kind: kind)
      assert_no_changes(-> { row.reload.attributes }, kind.inspect) { event "Delivery", tags: tag(row) }
      row.destroy!
    end
    assert_no_enqueued_jobs only: DeliveryEventJob
  end

  test "the tag is ignored for another team, another address or nonsense" do
    row = unconfirmed
    unchanged = ->(note, &event) { assert_no_changes(-> { row.reload.attributes }, note, &event) }
    unchanged.call("another address") { event "Delivery", to: @b.email, tags: tag(row) }
    unchanged.call("no address") { event "Delivery", to: nil, tags: tag(row) }
    ["", "x", "#{row.id}x", "-1", "9" * 30, {"a" => 1}, nil].each do |value|
      unchanged.call(value.inspect) { event "Delivery", tags: {"delivery" => [value]} }
    end
    unchanged.call("a list") { event "Delivery", tags: [row.id.to_s] }
    assert_response :ok

    other = create(:team)
    other.create_ses_configuration!(region: "us-east-1", encrypted_access_key_id: "A", encrypted_secret_access_key: "s",
      status: "verified", sns_delivery_topic_arn: "arn:other")
    other.subscribers.create!(email: @a.email, external_id: "same", subscribed: true)
    unchanged.call("another team") { event "Delivery", topic: "arn:other", tags: tag(row) }

    event "Delivery", to: " A@Example.com ", tags: tag(row)
    assert_equal "delivered", row.reload.status
  end

  test "on a topic that several teams share, the tag finds the team" do
    other = create(:team)
    other.create_ses_configuration!(region: "us-east-1", encrypted_access_key_id: "A", encrypted_secret_access_key: "s",
      status: "verified", sns_delivery_topic_arn: TOPIC)
    row = unconfirmed

    [["x"], "x", 1, nil].each { |tags| event "Delivery", tags: tags }
    assert_equal "failed", row.reload.status

    event "Delivery", tags: tag(row)
    assert_equal "delivered", row.reload.status
  end

  test "the log says whether the tag came back, and whether it is the row's" do
    ses { |email, _| {message_id: "ses-#{email[0]}"} }
    SendCampaignJob.perform_now((@campaign = campaign).id)
    said = ->(**options) { logged { event "Delivery", **options }[/received event_type="Delivery".* tag=(\S+)$/, 1] }

    assert_equal "match", said.call
    assert_equal "mismatch", said.call(tags: {"delivery" => ["0"]})
    assert_equal "none", said.call(tags: {"ses:configuration-set" => ["lewsnetter-default"]})
    assert_equal "none", said.call(tags: nil)
    assert_equal "no_row", said.call(id: "unknown")
    assert_equal "not_checked", said.call(tags: {"delivery" => ["BROKEN"]})

    lookup = Webhooks::Ses::SnsController.instance_method(:delivery_for)
    tries = 0
    Webhooks::Ses::SnsController.define_method(:delivery_for) do |*arguments|
      ((tries += 1) == 1) ? raise(ActiveRecord::StatementTimeout, "locked") : lookup.bind_call(self, *arguments)
    end
    Webhooks::Ses::SnsController.send(:private, :delivery_for)
    assert_equal "not_checked", said.call(id: "ses-b", tags: @tags[@b.email])
    assert_equal "delivered", @campaign.deliveries.find_by!(subscriber: @b).status
  ensure
    Webhooks::Ses::SnsController.define_method(:delivery_for, lookup) if lookup
    Webhooks::Ses::SnsController.send(:private, :delivery_for)
  end

  test "a test send has no row, so it has no tag" do
    ses
    SesSender.send_bulk(campaign: campaign, subscribers: [Subscriber.new(team: @team, email: "me@example.com")])
    assert_equal({"me@example.com" => {}}, @tags)
  end

  private

  def logged
    log = StringIO.new
    Rails.logger.broadcast_to(logger = ActiveSupport::Logger.new(log))
    yield
    log.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  def send_with_a_unanswered
    ses { |email, _| FakeSes::NO_ANSWER if email == @a.email }
    campaign.tap { SendCampaignJob.perform_now(it.id) }.reload
  end

  def in_flight = campaign.deliveries.create!(subscriber: @a, status: "sending")

  def unconfirmed = campaign.deliveries.create!(subscriber: @a, status: "failed", failure_kind: "unknown")

  def row_for(campaign) = campaign.deliveries.find_by!(subscriber: @a)

  def row_in_flight = Delivery.find_by!(subscriber: @a)

  def tags_in_flight = tag(row_in_flight)

  def tag(delivery) = {"delivery" => [delivery.id.to_s]}

  def event(type, id: "ses-a", to: @a.email, topic: TOPIC, tags: @tags[@a.email], bounce_type: "Permanent", bounce_subtype: "General")
    people = [{"emailAddress" => @a.email}]
    message = {"eventType" => type, "mail" => {"messageId" => id, "destination" => [to].compact, "tags" => tags},
               "bounce" => {"bounceType" => bounce_type, "bounceSubType" => bounce_subtype, "bouncedRecipients" => people},
               "complaint" => {"complainedRecipients" => people}, "reject" => {"reason" => "Bad content"}}
    post "/webhooks/ses/sns", headers: {"CONTENT_TYPE" => "application/json"},
      params: {"Type" => "Notification", "TopicArn" => topic, "Message" => message.to_json.sub("BROKEN", '\udc00x')}.to_json
    assert_response :ok
  end
end
