require "test_helper"
require "support/fake_ses"

# How fast an AWS account may send, and everything that has to keep to it.
class Ses::PaceTest < ActionDispatch::IntegrationTest
  include FakeSes
  include ActiveJob::TestHelper

  def queue_adapter_for_test = ActiveJob::QueueAdapters::TestAdapter.new

  setup do
    @original_sts = Aws.config[:sts]
    @config = @team.ses_configuration
    @config.update_columns(aws_account_id: "111122223333")
    @pace = Ses::Pace.for(@team)
    @pace.update_columns(max_per_second: 10)
    ses
  end

  teardown { Aws.config[:sts] = @original_sts }

  def other_team(**attributes)
    team = create(:team, sequences_enabled: true)
    team.create_ses_configuration!(encrypted_access_key_id: "OTHER", encrypted_secret_access_key: "s", region: "us-east-1",
      status: "verified", **attributes)
    team
  end

  def due(team, count, transactional: false)
    sender = team.sender_addresses.create!(email: "s#{team.id}@example.com", name: "S", verified: true, ses_status: "verified")
    sequence = create(:sequence, team: team, sender_address: sender, status: "active", transactional: transactional)
    sequence.steps.create!(delay_minutes: 0, subject: "One", body_markdown: "Hi#{EMAIL_FOOTER}")
    Array.new(count) do |n|
      subscriber = team.subscribers.create!(email: "t#{team.id}n#{n}@example.com", external_id: "n#{n}", subscribed: true)
      sequence.enrollments.create!(subscriber: subscriber, state: "active", current_step: 0, enrolled_at: 1.hour.ago, next_send_at: 1.minute.ago)
    end
  end

  # [enrollment id, seconds until it runs] for each step that was handed out
  def dispatched(at: Time.current)
    clear_enqueued_jobs
    SequenceDispatchJob.perform_now
    enqueued_jobs.select { it["job_class"] == "SequenceStepSendJob" }
      .map { [it["arguments"].first, it[:at] ? (it[:at] - at.to_f).round : 0] }
  end

  # The account's limits, as Amazon would answer.
  def limits(rate: 14.0, daily: 50_000.0, sent: 1_000.0, account: "444455556666")
    stubs = Aws.config[:sesv2][:stub_responses]
    Aws.config[:sesv2] = {stub_responses: stubs.merge(
      get_account: rate.is_a?(Exception) ? rate : {send_quota: {max_send_rate: rate, max_24_hour_send: daily, sent_last_24_hours: sent}}
    )}
    Aws.config[:sts] = {stub_responses: {get_caller_identity: {account: account}}}
  end

  test "emails go out at four fifths of the account's rate, whoever sends them" do
    freeze_time
    assert_equal [0, 0.125, 0.25], Array.new(3) { Ses::Pace.for(@team).take_slot.round(3) }
    travel 1.second
    assert_equal 0, @pace.reload.take_slot

    twin = other_team(aws_account_id: "111122223333")
    assert_equal 0.125, Ses::Pace.for(twin).take_slot.round(3)
    [other_team(aws_account_id: "111122223333", region: "eu-west-1"), other_team(aws_account_id: "999999999999"), other_team].each do |team|
      assert_equal 0, Ses::Pace.for(team).take_slot
    end
    assert_nil Ses::Pace.for(create(:team))
  end

  test "a clock that jumped back doesn't leave everyone waiting for the old time" do
    @pace.update_columns(next_slot_at: 1.day.from_now.to_f)
    assert_equal 0, @pace.take_slot
  end

  test "a campaign, a sequence step and a test send all wait their turn" do
    freeze_time
    SendCampaignJob.perform_now(campaign.id)
    enrollment = due(@team, 1).first
    SequenceStepSendJob.perform_now(enrollment.id, 0)
    post test_send_account_campaign_url(campaign)
    assert_equal 5, @calls.size
    assert_equal [0.125, 0.25, 0.375, 0.5], @slot_waits.map { it.round(3) }

    @pace.update_columns(next_slot_at: 1.minute.from_now.to_f)
    @slot_waits.clear
    post test_send_account_campaign_url(campaign)
    assert_equal [2], @slot_waits
  end

  test "too fast: the account sends at half speed, then climbs back" do
    freeze_time
    ses { |email, try| TOO_FAST if email == "a@example.com" && try == 1 }
    SendCampaignJob.perform_now(campaign.id)
    assert_equal 4, @pace.reload.per_second
    # Four tries for three people, and the first went right away.
    assert_equal 3, @slot_waits.size

    @pace.slow_down!
    assert_equal 4, @pace.per_second, "answers that were already on their way count once"
    travel 5.minutes
    assert_equal 8, @pace.per_second
    travel 1.hour
    assert_equal 8, @pace.per_second
    20.times do
      travel 3.seconds
      @pace.slow_down!
    end
    assert_in_delta 0.5, @pace.per_second, 0.05
  end

  test "no connection doesn't slow the account down" do
    ses { |_, try| NO_CONNECTION if try == 1 }
    SendCampaignJob.perform_now(campaign.id)
    assert_nil @pace.reload.slowed_to
  end

  test "a campaign reads the account's limits before it starts" do
    @config.update_columns(aws_account_id: nil)
    limits
    SendCampaignJob.perform_now(campaign.id)
    pace = Ses::Pace.for(@team.reload)
    assert_equal ["444455556666:us-east-1", 14.0], [pace.account_key, pace.max_per_second]
    assert_equal ["444455556666", 50_000, 1_000], @config.reload.values_at(:aws_account_id, :quota_max_send_24h, :quota_sent_last_24h)
  end

  test "a campaign goes out when Amazon doesn't tell its limits" do
    denied = Aws::SESV2::Errors::ServiceError.new(Seahorse::Client::RequestContext.new, "denied")
    [denied, NO_CONNECTION].each do |error|
      limits(rate: error)
      c = campaign
      SendCampaignJob.perform_now(c.id)
      assert_equal ["sent", 3], [c.reload.status, c.stats["sent"]]
      assert_equal 10, @pace.reload.max_per_second
    end
  end

  test "without an account number, teams with the same key share a pace" do
    Aws.config[:sts] = {stub_responses: {get_caller_identity: "AccessDenied"}}
    a, b = Array.new(2) { other_team }
    Ses::Pace.refresh(a)
    assert_nil a.ses_configuration.aws_account_id
    assert_equal Ses::Pace.for(a), Ses::Pace.for(b)
    assert_not_includes Ses::Pace.for(a).account_key, "OTHER"
  end

  test "new keys can be another account's" do
    @config.update!(encrypted_access_key_id: "NEW")
    assert_nil @config.aws_account_id
    @config.update!(physical_postal_address: "1 Main St", aws_account_id: "1")
    assert_equal "1", @config.reload.aws_account_id
  end

  test "sequences get what the account sends in a minute, spread over that minute" do
    freeze_time
    @pace.update_columns(max_per_second: 1)
    enrollments = due(@team, 60)
    handed_out = dispatched
    assert_equal enrollments.first(48).map(&:id), handed_out.map(&:first)
    assert_equal [0, 1, 2, 3, 5], handed_out.first(5).map(&:last)
    assert_equal 58, handed_out.last.last
  end

  test "a sequence shares the account with a running campaign, not with one whose worker died" do
    @pace.update_columns(max_per_second: 1)
    due(@team, 60)
    c = Campaign.find(campaign.id)
    c.update_columns(status: "sending", updated_at: Time.current)
    assert_equal 24, dispatched.size
    c.update_columns(updated_at: 1.hour.ago)
    assert_equal 48, dispatched.size
  end

  test "teams on one account take turns, and a slow account doesn't hold up another" do
    @pace.update_columns(max_per_second: 1)
    twin = other_team(aws_account_id: "111122223333")
    fast = other_team(aws_account_id: "999999999999")
    mine, theirs, fast_ones = due(@team, 40), due(twin, 40), due(fast, 100)
    handed_out = dispatched.map(&:first)
    assert_equal [24, 24, 100], [mine, theirs, fast_ones].map { |list| (list.map(&:id) & handed_out).size }
    turns = handed_out - fast_ones.map(&:id)
    assert_equal [mine[0], theirs[0], mine[1], theirs[1]].map(&:id).each_slice(2).map(&:sort), turns.first(4).each_slice(2).map(&:sort)
  end

  test "a team without Amazon SES still has its steps handed out" do
    @config.destroy!
    due(@team.reload, 3)
    assert_equal 3, dispatched.size
  end

  test "sequences read the limits again once an hour" do
    due(@team, 1)
    2.times { SequenceDispatchJob.perform_now }
    assert_enqueued_jobs 1, only: RefreshSesLimitsJob
    travel 61.minutes
    SequenceDispatchJob.perform_now
    assert_enqueued_jobs 2, only: RefreshSesLimitsJob
    limits(rate: 20.0)
    perform_enqueued_jobs(only: RefreshSesLimitsJob)
    assert_equal 20, @pace.reload.max_per_second
  end

  test "a step that would wait long for its turn gives its worker back and stays due" do
    freeze_time
    enrollment = due(@team, 1).first
    @pace.update_columns(next_slot_at: 6.seconds.from_now.to_f)
    SequenceStepSendJob.perform_now(enrollment.id, 0)
    assert_equal [[], Time.current, 0], [@calls, enrollment.reload.next_send_at, enrollment.attempts]
    assert_equal [enrollment.id], dispatched.map(&:first)
  end

  test "Amazon turning the account away holds every sequence on it, and one email tries first" do
    twin = other_team(aws_account_id: "111122223333")
    mine, theirs = due(@team, 3), due(twin, 1)
    {"SendingPausedException" => 1.hour, TOO_FAST => 1.minute}.each do |answer, hold|
      freeze_time
      SequenceEnrollment.update_all(next_send_at: 1.minute.ago, state: "active", current_step: 0)
      Delivery.delete_all
      ses { answer }
      SequenceStepSendJob.perform_now(mine[0].id, 0)
      calls = @calls.size
      assert_empty dispatched
      [mine[1], theirs[0]].each do |enrollment|
        SequenceStepSendJob.perform_now(enrollment.id, 0)
        assert_equal [hold.from_now, 0], [enrollment.reload.next_send_at, enrollment.attempts]
        assert enrollment.sequence.sending_blocked_reason
      end
      assert_equal calls, @calls.size

      travel hold
      # Still turned away: only one of them asks.
      [mine[1], theirs[0]].each { SequenceStepSendJob.perform_now(it.id, 0) }
      assert_equal 1, @calls.drop(calls).uniq.size

      travel hold + 3.minutes
      ses
      [*mine, *theirs].each { SequenceStepSendJob.perform_now(it.id, 0) }
      assert_equal 4, Delivery.sent.count
      assert_nil @pace.reload.held_until
      assert_nil mine[0].sequence.reload.sending_blocked_reason
    end
  end

  test "when a hold runs out, one step goes and the others wait for its answer" do
    freeze_time
    @pace.hold!("Wait", 1.minute)
    assert_equal 1.minute.from_now, @pace.hold_ends_at
    travel 1.minute
    copies = Array.new(3) { Ses::Pace.find(@pace.id) }
    assert_equal [nil, 2.minutes.from_now, 2.minutes.from_now], copies.map(&:hold_ends_at)
  end

  test "one team's wrong key or unverified sender doesn't hold other teams on the account" do
    enrollment = due(@team, 1).first
    ["AccessDeniedException", "MailFromDomainNotVerifiedException"].each do |answer|
      ses { answer }
      enrollment.update_columns(next_send_at: 1.minute.ago)
      freeze_time
      SequenceStepSendJob.perform_now(enrollment.id, 0)
      assert_nil @pace.reload.held_until
      assert_equal 1.hour.from_now, enrollment.reload.next_send_at
    end
  end

  test "three sequence sends cut off by a crash don't hold the others" do
    first, *cut_off = due(@team, 4)
    cut_off.each { |enrollment| enrollment.sequence.steps.first.campaign.deliveries.create!(subscriber: enrollment.subscriber, status: "sending") }
    cut_off.each { |enrollment| SequenceStepSendJob.perform_now(enrollment.id, 0) }
    assert_empty @calls
    SequenceStepSendJob.perform_now(first.id, 0)
    assert_equal 1, @calls.size
  end

  test "missing answers hold the account after three in a row, whichever sequence they were for" do
    steps = [due(@team, 2), due(other_team(aws_account_id: "111122223333"), 3)].flatten
    ses { NO_ANSWER }
    steps.each { SequenceStepSendJob.perform_now(it.id, 0) }
    assert_equal 3, @calls.size
    assert @pace.reload.held?

    # An answer in between starts the count again.
    @pace.update_columns(held_until: nil, unanswered_in_a_row: 2)
    ses
    SequenceEnrollment.update_all(next_send_at: 1.minute.ago)
    SequenceStepSendJob.perform_now(steps.last.id, 0)
    assert_equal 0, @pace.reload.unanswered_in_a_row
  end

  test "a campaign isn't kept back by a hold, and its first email ends it" do
    @pace.hold!("Wait", 1.hour)
    c = campaign
    SendCampaignJob.perform_now(c.id)
    assert_equal ["sent", nil], [c.reload.status, @pace.reload.held_until]
  end

  test "a pace that can't be saved doesn't stop a send" do
    busy = ->(*, **) { raise ActiveRecord::StatementTimeout, "locked" }
    original = Ses::Pace.instance_method(:with_lock)
    Ses::Pace.define_method(:with_lock, &busy)
    c = campaign
    SendCampaignJob.perform_now(c.id)
    assert_equal ["sent", 3], [c.reload.status, c.stats["sent"]]
  ensure
    Ses::Pace.send(:remove_method, :with_lock)
    assert_equal original.owner, Ses::Pace.instance_method(:with_lock).owner
  end
end
