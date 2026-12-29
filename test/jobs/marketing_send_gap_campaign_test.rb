require "test_helper"

# The team's marketing send gap as a campaign sees it: anyone who got a
# marketing email too recently is skipped, and the skip is recorded.
class MarketingSendGapCampaignTest < ActiveJob::TestCase
  MJML = "<mjml><mj-body><mj-section><mj-column><mj-text>Hi#{EMAIL_FOOTER_MJML}</mj-text></mj-column></mj-section></mj-body></mjml>"

  setup do
    @team = create(:team)
    @sender = @team.sender_addresses.create!(email: "from@example.com", verified: true, ses_status: "verified")
    @recent = @team.subscribers.create!(email: "recent@example.com", external_id: "recent")
    @rested = @team.subscribers.create!(email: "rested@example.com", external_id: "rested")
    @fresh = @team.subscribers.create!(email: "fresh@example.com", external_id: "fresh")
    @recent.update_columns(last_marketing_sent_at: 5.hours.ago)
    @rested.update_columns(last_marketing_sent_at: 3.days.ago)

    @original_ses = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
  end

  teardown do
    Rails.application.config.ses_client = @original_ses
  end

  test "with no gap set, everyone gets the campaign" do
    campaign = send_campaign

    assert_equal 3, campaign.stats["sent"]
    assert_equal 0, campaign.stats["gap_skipped"]
    assert_equal 3, campaign.deliveries.sent.count
  end

  test "skips subscribers inside the gap and records why" do
    @team.update!(marketing_send_gap_hours: 48)

    campaign = send_campaign

    assert_equal 2, campaign.stats["sent"]
    assert_equal 1, campaign.stats["gap_skipped"]
    skipped = campaign.deliveries.find_by!(subscriber: @recent)
    assert_equal "skipped", skipped.status
    assert_nil skipped.ses_message_id
    assert_match(/send gap/i, skipped.error_message)
    assert_equal [@rested.id, @fresh.id].sort, campaign.deliveries.sent.pluck(:subscriber_id).sort
    assert_equal 1, campaign.delivery_stats[:skipped]
  end

  test "a skipped subscriber keeps their gap clock and isn't counted as contacted" do
    @team.update!(marketing_send_gap_hours: 48)
    before = @recent.last_marketing_sent_at

    freeze_time do
      send_campaign
      assert_in_delta before, @recent.reload.last_marketing_sent_at, 1.second
      assert_equal 0, @recent.times_contacted
      assert_equal Time.current, @fresh.reload.last_marketing_sent_at
    end
  end

  test "resuming the send doesn't mail the skipped subscriber" do
    @team.update!(marketing_send_gap_hours: 48)
    campaign = send_campaign
    @recent.update_columns(last_marketing_sent_at: 1.week.ago)
    campaign.update_columns(status: "failed")

    SendCampaignJob.perform_now(campaign.id, resume: true)

    assert_equal "skipped", campaign.deliveries.find_by!(subscriber: @recent).status
    assert_equal 2, campaign.reload.deliveries.sent.count
    assert_equal 1, campaign.stats["gap_skipped"]
  end

  test "a resume reconciles a missed skip even when nobody is left to mail" do
    @team.update!(marketing_send_gap_hours: 48)
    campaign = send_campaign
    campaign.update_columns(status: "failed", stats: campaign.stats.merge("gap_skipped" => 0))
    assert_empty campaign.unsent_audience

    SendCampaignJob.perform_now(campaign.id, resume: true)

    assert campaign.reload.sent?
    assert_equal 1, campaign.stats["gap_skipped"]
    assert_equal 2, campaign.stats["sent"]
  end

  test "a resume counts earlier and new skips exactly once" do
    @team.update!(marketing_send_gap_hours: 48)
    campaign = @team.campaigns.create!(subject: "News", body_mjml: MJML, sender_address: @sender,
      status: "failed", all_subscribers_confirmed: true, stats: {"gap_skipped" => 1})
    [@recent, @rested].each { |subscriber| campaign.deliveries.create!(subscriber: subscriber, status: "skipped") }
    @fresh.update_columns(last_marketing_sent_at: 1.hour.ago)

    SendCampaignJob.perform_now(campaign.id, resume: true)

    assert_equal 3, campaign.deliveries.skipped.count
    assert_equal 3, campaign.reload.stats["gap_skipped"]
  end

  test "a resume keeps skips already counted even if a subscriber was deleted" do
    @team.update!(marketing_send_gap_hours: 48)
    campaign = send_campaign
    @recent.destroy!
    campaign.update_columns(status: "failed")

    SendCampaignJob.perform_now(campaign.id, resume: true)

    assert_equal 1, campaign.reload.stats["gap_skipped"]
  end

  test "a sequence email inside the gap makes the campaign skip that subscriber" do
    @team.update!(marketing_send_gap_hours: 48, sequences_enabled: true)
    @recent.update_columns(last_marketing_sent_at: nil)
    run_sequence_step(@fresh, transactional: false)

    campaign = send_campaign

    assert_equal "skipped", campaign.deliveries.find_by!(subscriber: @fresh).status
  end

  test "a transactional sequence email doesn't count toward the gap" do
    @team.update!(marketing_send_gap_hours: 48, sequences_enabled: true)
    run_sequence_step(@fresh, transactional: true)

    campaign = send_campaign

    assert_equal "sent", campaign.deliveries.find_by!(subscriber: @fresh).status
  end

  test "a refused send gives the gap back" do
    refusal = ses_refusal
    @team.update!(marketing_send_gap_hours: 48)
    failing = Object.new
    failing.define_singleton_method(:send_email) { |**| raise refusal }
    failing.define_singleton_method(:get_account) { raise refusal }
    Rails.application.config.ses_client = nil
    original_client_for = Ses::ClientFor.method(:call)
    Ses::ClientFor.define_singleton_method(:call) { |_team, **| failing }
    begin
      send_campaign
    ensure
      Ses::ClientFor.define_singleton_method(:call, original_client_for)
    end

    assert_nil @fresh.reload.last_marketing_sent_at
    assert_in_delta 3.days.ago, @rested.reload.last_marketing_sent_at, 5.seconds
  end

  test "a send that blows up gives the slot back, so the resume mails them" do
    @team.update!(marketing_send_gap_hours: 48)
    template = @team.email_templates.create!(name: "T", mjml_body: MJML)
    campaign = @team.campaigns.create!(subject: "News", email_template: template, body_mjml: MJML, sender_address: @sender,
      status: "draft", all_subscribers_confirmed: true)
    original = SesSender.method(:send_bulk)
    SesSender.define_singleton_method(:send_bulk) { |**| raise "SES client blew up" }
    begin
      assert_raises(RuntimeError) { SendCampaignJob.perform_now(campaign.id) }
    ensure
      SesSender.define_singleton_method(:send_bulk, original)
    end
    assert_nil @fresh.reload.last_marketing_sent_at
    assert campaign.reload.failed?
    assert_equal [@recent.id], campaign.deliveries.skipped.pluck(:subscriber_id)

    SendCampaignJob.perform_now(campaign.id, resume: true)

    assert campaign.reload.sent?
    assert_equal [@rested.id, @fresh.id].sort, campaign.deliveries.sent.pluck(:subscriber_id).sort
    assert_equal 1, campaign.delivery_stats[:skipped]
    assert_equal 1, campaign.stats["gap_skipped"]
  end

  test "resuming a send whose worker was killed after the batch claim mails the rest of the batch" do
    @team.update!(marketing_send_gap_hours: 48)
    template = @team.email_templates.create!(name: "T", mjml_body: MJML)
    campaign = @team.campaigns.create!(subject: "News", email_template: template, body_mjml: MJML, sender_address: @sender,
      status: "draft", all_subscribers_confirmed: true)

    # The worker claims the batch, then is killed (deploy restart, OOM)
    # before SesSender mails anyone: no rescue runs, no Delivery exists.
    MarketingSendGap.new(@team).claim([@rested.id, @fresh.id], campaign: campaign)
    campaign.update_columns(status: "sending", updated_at: 1.hour.ago)
    assert campaign.reload.resumable?

    SendCampaignJob.perform_now(campaign.id, resume: true)

    assert_equal [@rested.id, @fresh.id].sort, campaign.reload.deliveries.sent.pluck(:subscriber_id).sort
    assert_equal "skipped", campaign.deliveries.find_by!(subscriber: @recent).status
  end

  test "a resume that fails to send clears the killed run's claim" do
    @team.update!(marketing_send_gap_hours: 48)
    campaign = killed_campaign(claimed: [@fresh], at: 1.hour.ago)
    rested_stamp = @rested.reload.last_marketing_sent_at

    with_send_bulk(->(**) { raise "SES client blew up" }) do
      assert_raises(RuntimeError) { SendCampaignJob.perform_now(campaign.id, resume: true) }
    end

    assert_nil @fresh.reload.last_marketing_sent_at
    assert_nil @fresh.last_marketing_campaign_id
    assert_equal rested_stamp, @rested.reload.last_marketing_sent_at
  end

  test "a resume whose emails SES rejects clears the killed run's claim" do
    @team.update!(marketing_send_gap_hours: 48)
    campaign = killed_campaign(claimed: [@fresh], at: 1.hour.ago)

    rejected = lambda do |subscribers:, **|
      SesSender::Result.new(message_ids: [], suppressed: [], already_delivered: [],
        failed: subscribers.map { |subscriber| {subscriber: subscriber, error: "Throttled"} })
    end
    with_send_bulk(rejected) { SendCampaignJob.perform_now(campaign.id, resume: true) }

    assert_nil @fresh.reload.last_marketing_sent_at
    assert_equal "sent", send_campaign.deliveries.find_by!(subscriber: @fresh).status
  end

  test "a resume keeps the claim of a run that woke up and mailed them" do
    @team.update!(marketing_send_gap_hours: 48)
    claimed_at = 20.minutes.ago.floor(6)
    campaign = killed_campaign(claimed: [@fresh], at: claimed_at)

    fresh = @fresh
    send_bulk = SesSender.method(:send_bulk)
    other_run_first = lambda do |campaign:, subscribers:, **|
      Delivery.create!(campaign: campaign, subscriber: fresh, status: "sent", ses_message_id: "other-run", sent_at: Time.current)
      send_bulk.call(campaign: campaign, subscribers: subscribers)
    end
    with_send_bulk(other_run_first) { SendCampaignJob.perform_now(campaign.id, resume: true) }

    assert_equal "other-run", campaign.deliveries.find_by!(subscriber: @fresh).ses_message_id
    assert_equal claimed_at, @fresh.reload.last_marketing_sent_at
    assert_equal campaign.id, @fresh.last_marketing_campaign_id
  end

  test "a sequence email sent after the killed campaign started still blocks the resume" do
    @team.update!(marketing_send_gap_hours: 48, sequences_enabled: true)
    template = @team.email_templates.create!(name: "T", mjml_body: MJML)
    campaign = @team.campaigns.create!(subject: "News", email_template: template, body_mjml: MJML, sender_address: @sender,
      status: "draft", all_subscribers_confirmed: true)

    # The campaign claims @rested, then the worker dies. Before the resume,
    # a sequence email goes out to @fresh.
    MarketingSendGap.new(@team).claim([@rested.id], campaign: campaign)
    campaign.update_columns(status: "sending", updated_at: 1.hour.ago)
    run_sequence_step(@fresh, transactional: false)
    assert_nil @fresh.reload.last_marketing_campaign_id

    SendCampaignJob.perform_now(campaign.id, resume: true)

    assert_equal "sent", campaign.deliveries.find_by!(subscriber: @rested).status
    assert_equal "skipped", campaign.deliveries.find_by!(subscriber: @fresh).status
  end

  test "another campaign's claim still blocks this one" do
    @team.update!(marketing_send_gap_hours: 48)
    other = send_campaign
    assert_equal other.id, @fresh.reload.last_marketing_campaign_id

    campaign = send_campaign

    assert_equal "skipped", campaign.deliveries.find_by!(subscriber: @fresh).status
  end

  private

  # A campaign whose worker claimed these subscribers, then died before
  # mailing anyone.
  def killed_campaign(claimed:, at:)
    template = @team.email_templates.create!(name: "T", mjml_body: MJML)
    campaign = @team.campaigns.create!(subject: "News", email_template: template, body_mjml: MJML, sender_address: @sender,
      status: "draft", all_subscribers_confirmed: true)
    MarketingSendGap.new(@team).claim(claimed.map(&:id), campaign: campaign, at: at)
    campaign.update_columns(status: "sending", updated_at: at)
    campaign
  end

  def with_send_bulk(replacement)
    original = SesSender.method(:send_bulk)
    SesSender.define_singleton_method(:send_bulk, &replacement)
    yield
  ensure
    SesSender.define_singleton_method(:send_bulk, original)
  end

  def send_campaign
    template = @team.email_templates.create!(name: "T", mjml_body: MJML)
    campaign = @team.campaigns.create!(subject: "News", email_template: template, body_mjml: MJML, sender_address: @sender,
      status: "draft", all_subscribers_confirmed: true)
    SendCampaignJob.perform_now(campaign.id)
    campaign.reload
  end

  def run_sequence_step(subscriber, transactional:)
    sequence = @team.sequences.create!(name: "Seq #{transactional}", status: "active", trigger_type: "event",
      trigger_event_name: "x", sender_address: @sender, transactional: transactional)
    sequence.steps.create!(delay_minutes: 0, subject: "Step", body_markdown: "Step#{EMAIL_FOOTER}")
    enrollment = sequence.enrollments.create!(subscriber: subscriber, state: "active", current_step: 0,
      enrolled_at: 1.hour.ago, next_send_at: 1.minute.ago)
    SequenceStepSendJob.perform_now(enrollment.id, 0)
    assert_equal 1, Delivery.where(subscriber: subscriber, sequence_step: sequence.steps.first).sent.count
  end
end
