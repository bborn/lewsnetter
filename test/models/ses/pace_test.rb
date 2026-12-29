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
    @pace.update_columns(max_per_second: 10, checked_at: Time.current)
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
    Team.all.each { Ses::Pace.for(it) }
    Ses::Pace.update_all(checked_at: Time.current)
    SequenceDispatchJob.perform_now
    enqueued_jobs.select { it["job_class"] == "SequenceStepSendJob" }
      .map { [it["arguments"].first, it[:at] ? (it[:at] - at.to_f).round : 0] }
  end

  # As if the sending worker did `per_minute`, and had `backlog` steps to go.
  def with_worker(per_minute, backlog: 0)
    speed = SequenceDispatchJob::WORKER_PER_MINUTE
    original = SequenceDispatchJob.method(:backlog)
    silence_warnings { SequenceDispatchJob.const_set(:WORKER_PER_MINUTE, per_minute) }
    SequenceDispatchJob.define_singleton_method(:backlog) { backlog }
    yield
  ensure
    silence_warnings { SequenceDispatchJob.const_set(:WORKER_PER_MINUTE, speed) }
    SequenceDispatchJob.define_singleton_method(:backlog, original)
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

  test "a campaign of another team on the account takes its half too" do
    @pace.update_columns(max_per_second: 1)
    due(@team, 60)
    twin = other_team(aws_account_id: "111122223333")
    twin.campaigns.create!(subject: "Theirs", body_markdown: "Hi").update_columns(status: "sending", updated_at: Time.current)
    assert_equal 24, dispatched.size
    twin.ses_configuration.update_columns(aws_account_id: "999999999999")
    assert_equal 48, dispatched.size
  end

  test "teams on one account take turns, and what one doesn't need goes to the others" do
    @pace.update_columns(max_per_second: 1)
    twin, small = Array.new(2) { other_team(aws_account_id: "111122223333") }
    mine, theirs, few = due(@team, 40), due(twin, 40), due(small, 2)
    handed_out = dispatched.map(&:first)
    assert_equal [23, 23, 2], [mine, theirs, few].map { |list| (list.map(&:id) & handed_out).size }
    assert_equal [mine[0], theirs[0], few[0]].map(&:id), handed_out.first(3).sort
  end

  test "the team that has waited longest goes first when there isn't room for one of each" do
    @pace.update_columns(max_per_second: 0.05)
    first = due(@team, 1).first
    second = due(other_team(aws_account_id: "111122223333"), 1).first
    third = due(other_team(aws_account_id: "111122223333"), 1).first
    third.update_columns(next_send_at: 1.hour.ago)
    second.update_columns(next_send_at: 30.minutes.ago)
    assert_equal [third.id, second.id, first.id], dispatched.map(&:first)
  end

  test "a big account doesn't push a small one's steps to the back" do
    with_worker(20) do
      freeze_time
      @pace.update_columns(max_per_second: 200)
      small = other_team(aws_account_id: "999999999999")
      big_ones, small_ones = due(@team, 30), due(small, 3)
      Ses::Pace.for(small).update_columns(max_per_second: 0.125)

      handed_out = dispatched
      assert_equal 20, handed_out.size, "no more than the worker can do"
      by_id = handed_out.to_h
      assert_equal [0, 20, 40], small_ones.map { by_id[it.id] }
      assert_in_delta 57, big_ones.filter_map { by_id[it.id] }.max, 3, "the rest is spread over the minute"
      assert_equal handed_out.map(&:last).sort, handed_out.map(&:last), "workers take jobs in the order they were added"
    end
  end

  test "a worker that has fallen behind gets less, and every account still gets a step" do
    with_worker(20, backlog: 15) do
      due(@team, 30)
      assert_equal 5, dispatched.size
    end
    with_worker(20, backlog: 100) do
      due(other_team, 30)
      assert_equal 2, dispatched.size
    end
  end

  test "keys that can't be decrypted only stop their own team" do
    broken = other_team
    enrollments = due(@team, 2)
    due(broken, 2)
    broken.campaigns.create!(subject: "Theirs", body_markdown: "Hi").update_columns(status: "sending", updated_at: Time.current)
    Ses::Pace.for(broken).update_columns(checked_at: Time.current)
    Team::SesConfiguration.connection.execute("UPDATE team_ses_configurations SET encrypted_access_key_id = '{\"p\":\"AAAA\",\"h\":{\"iv\":\"AAAA\",\"at\":\"AAAA\"}}', aws_account_id = NULL WHERE team_id = #{broken.id}")
    clear_enqueued_jobs
    @pace.update_columns(checked_at: Time.current)
    SequenceDispatchJob.perform_now
    assert_equal enrollments.map(&:id), enqueued_jobs.select { it["job_class"] == "SequenceStepSendJob" }.map { it["arguments"].first }

    SendCampaignJob.perform_now(campaign.id)
    assert_equal 5, @calls.size
  end

  test "steps that no worker has got to yet count as handed out" do
    adapter = SequenceStepSendJob.queue_adapter
    assert_equal 0, SequenceDispatchJob.backlog
    asked = nil
    original = SolidQueue::Queue.method(:new)
    SolidQueue::Queue.define_singleton_method(:new) { |name| (asked = name) && Struct.new(:size).new(7) }
    SequenceStepSendJob.define_singleton_method(:queue_adapter) { ActiveJob::QueueAdapters::SolidQueueAdapter.new }
    assert_equal [7, "sequences"], [SequenceDispatchJob.backlog, asked]
  ensure
    SolidQueue::Queue.define_singleton_method(:new, original)
    SequenceStepSendJob.define_singleton_method(:queue_adapter) { adapter }
    SequenceStepSendJob.singleton_class.send(:remove_method, :queue_adapter)
  end

  test "the account number is looked up even when the keys may not ask for the limits" do
    limits(rate: Aws::SESV2::Errors::ServiceError.new(Seahorse::Client::RequestContext.new, "denied"))
    teams = [other_team, other_team(encrypted_access_key_id: "THIRD")]
    teams.each { Ses::Pace.refresh(it) }
    assert_equal ["444455556666:us-east-1"], teams.map { Ses::Pace.for(it).account_key }.uniq
    assert_equal [nil, nil], Ses::Pace.for(teams.first).values_at(:max_per_second, :checked_at), "the next team may be allowed to ask"
  end

  test "a team without Amazon SES still has its steps handed out" do
    @config.destroy!
    due(@team.reload, 3)
    assert_equal 3, dispatched.size
  end

  test "sequences read the limits before the first step, and again once an hour" do
    due(@team, 1)
    @pace.update_columns(checked_at: nil)
    SequenceDispatchJob.perform_now
    assert_no_enqueued_jobs only: SequenceStepSendJob
    2.times { SequenceDispatchJob.perform_now }
    assert_enqueued_jobs 1, only: RefreshSesLimitsJob
    assert_enqueued_jobs 2, only: SequenceStepSendJob
    travel 61.minutes
    SequenceDispatchJob.perform_now
    assert_enqueued_jobs 2, only: RefreshSesLimitsJob
    assert_enqueued_jobs 3, only: SequenceStepSendJob
    limits(rate: 20.0)
    perform_enqueued_jobs(only: RefreshSesLimitsJob)
    assert_equal 20, @pace.reload.max_per_second
  end

  test "every team with the same keys moves to the account's own pace" do
    teams = Array.new(3) { other_team }
    teams.each { due(it, 1) }
    limits(rate: 1.0)
    SequenceDispatchJob.perform_now
    perform_enqueued_jobs(only: RefreshSesLimitsJob)
    assert_equal ["444455556666:us-east-1"], teams.map { Ses::Pace.for(it.reload).account_key }.uniq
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
    {"SendingPausedException" => 1.hour, "LimitExceededException" => 1.hour, TOO_FAST => 1.minute}.each do |answer, hold|
      freeze_time
      SequenceEnrollment.update_all(next_send_at: 1.minute.ago, state: "active", current_step: 0)
      Delivery.delete_all
      ses { answer }
      SequenceStepSendJob.perform_now(mine[0].id, 0)
      calls = @calls.size
      assert_empty dispatched
      assert_equal hold.from_now, @pace.reload.held_until
      [mine[1], theirs[0]].each do |enrollment|
        SequenceStepSendJob.perform_now(enrollment.id, 0)
        assert_equal [Time.current, 0], [enrollment.reload.next_send_at, enrollment.attempts]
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
    assert_nil @pace.unless_held { flunk }
    travel 1.minute
    copies = Array.new(3) { Ses::Pace.find(@pace.id) }
    answers = copies.first.unless_held do
      others = copies.drop(1).map { |copy| copy.unless_held { flunk } }
      travel 61.seconds
      others + [copies.last.unless_held { flunk }]
    end
    assert_equal [nil, nil, nil], answers
    # Two that ask at the very same moment.
    late = Ses::Pace.find(@pace.id)
    late.define_singleton_method(:reload) { self }
    copies.first.unless_held { assert_nil late.unless_held { flunk } }
    # Nobody heard from Amazon, so the next one may go right away.
    assert_equal :mine, copies.last.unless_held { :mine }

    travel 3.minutes
    @pace.reload.unless_held do
      travel 121.seconds
      assert_equal :next, copies.last.unless_held { :next }, "the first one's worker may have died"
    end
  end

  test "a step that loses the first turn is put back as it was" do
    @team.update!(marketing_send_gap_hours: 24)
    sequence = sequence_with("One", "Two", action_trigger: "click", action_exit: true)
    enrollment = sequence.enroll!(@a)
    travel(1.minute) { SequenceStepSendJob.perform_now(enrollment.id, 0) }
    travel 2.days
    @pace.reload.update_columns(held_until: 1.second.ago, hold_reason: "Wait")
    original = MarketingSendGap.instance_method(:claim)
    pace = @pace
    # Someone else takes the turn while this step is getting ready.
    MarketingSendGap.define_method(:claim) do |*args, **options|
      Ses::Pace.where(id: pace.id).update_all(held_until: 2.minutes.from_now)
      original.bind_call(self, *args, **options)
    end
    freeze_time
    SequenceStepSendJob.perform_now(enrollment.id, 1)
    assert_equal [1, 0, 0, Time.current], enrollment.reload.values_at(:current_step, :attempts, :pending_action_step, :next_send_at)
    assert_equal 1, @calls.size
    assert_nil MarketingSendGap.new(@team).next_allowed_at(@a.id)
  ensure
    MarketingSendGap.define_method(:claim, original)
  end

  test "after a hold, one team's broken sender or unmailable people don't keep the others waiting" do
    twin = other_team(aws_account_id: "111122223333")
    bad = due(twin, 3)
    twin_addresses = twin.subscribers.map(&:email)
    good = due(@team, 3)
    ["MailFromDomainNotVerifiedException", "InvalidClientTokenId", "MessageRejected"].each do |answer|
      SequenceEnrollment.update_all(next_send_at: 1.minute.ago, state: "active", current_step: 0, attempts: 0)
      Delivery.delete_all
      ses { |email, _| answer if twin_addresses.include?(email) }
      @pace.update_columns(held_until: 1.second.ago, hold_reason: "Wait")
      freeze_time
      SequenceStepSendJob.perform_now(bad.first.id, 0)
      assert_nil @pace.reload.held_until, "Amazon is answering, so nobody has to go one at a time"
      [*bad, *good].each { SequenceStepSendJob.perform_now(it.id, 0) }
      assert_equal 3, Delivery.sent.count, answer
      assert_equal [1.hour.from_now], bad.map { it.reload.next_send_at }.uniq
    end

    SequenceEnrollment.update_all(next_send_at: 1.minute.ago, state: "active", current_step: 0, attempts: 0)
    Delivery.delete_all
    twin.subscribers.update_all(subscribed: false)
    twin.sequences.first.steps.first.campaign.update_columns(body_markdown: "No footer")
    good.first.subscriber.then { |s| Suppression.create!(team: @team, email: s.email, reason: "manual") }
    @pace.update_columns(held_until: 1.second.ago, hold_reason: "Wait")
    calls = @calls.size
    [*bad, *good].each { SequenceStepSendJob.perform_now(it.id, 0) }
    assert_equal 2, @calls.size - calls
    assert_nil @pace.reload.held_until
  end

  test "an email that never reaches Amazon gives the first turn back" do
    broken = due(@team, 1).first
    fine = due(other_team(aws_account_id: "111122223333"), 1).first
    broken.sequence.steps.first.campaign.update_columns(body_markdown: "No footer")
    freeze_time
    @pace.update_columns(held_until: 1.second.ago, hold_reason: "Wait")
    SequenceStepSendJob.perform_now(broken.id, 0)
    assert_empty @calls
    assert_equal 1.hour.from_now, broken.reload.next_send_at
    SequenceStepSendJob.perform_now(fine.id, 0)
    assert_equal 1, @calls.size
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

  test "a sequence step gives up sooner than a campaign, which has nobody waiting behind it" do
    ses { TOO_FAST }
    SequenceStepSendJob.perform_now(due(@team, 1).first.id, 0)
    assert_equal [1, 2], @waits
  end

  test "two workers never get the same slot, and no missing answer is forgotten" do
    a, b = Array.new(2) { Ses::Pace.find(@pace.id) }
    freeze_time
    assert_equal [0, 0.125], [a, b].map { it.take_slot.round(3) }
    [a, b, a].each { it.unanswered!("Wait") }
    assert @pace.reload.held?
  end

  test "a clock that was set back doesn't stop the account" do
    freeze_time
    @pace.update_columns(slowed_to: 2.0, slowed_at: 1.day.from_now.to_f)
    assert_equal 2, @pace.per_second
  end

  test "only the right two keys share a pace, and a changed secret can be another account's" do
    a, b = other_team, other_team(encrypted_secret_access_key: "guess")
    assert_not_equal Ses::Pace.for(a), Ses::Pace.for(b)
    @config.update!(encrypted_secret_access_key: "new")
    assert_nil @config.aws_account_id
  end

  test "an account number that comes back after the keys changed isn't saved" do
    @config.update_columns(aws_account_id: nil)
    limits
    id = @config.id
    Aws.config[:sts] = {stub_responses: {get_caller_identity: ->(_) do
      Team::SesConfiguration.find(id).update!(encrypted_access_key_id: "NEW")
      {account: "444455556666"}
    end}}
    Ses::Pace.refresh(@team)
    assert_equal ["NEW", nil], @config.reload.values_at(:encrypted_access_key_id, :aws_account_id)
    assert_empty Ses::Pace.where(account_key: "444455556666:us-east-1")
  end

  test "a region that doesn't exist, or a busy database, doesn't stop the limits from being asked" do
    assert_equal "us-east-1", @team.ses_configuration.tap { it.region = " US-East-1 " }.region
    @config.reload.update_columns(region: "no where")
    assert_equal [10, "111122223333:no where"], [@pace.reload.max_per_second, Ses::Pace.refresh(@team.reload).account_key]

    @config.update_columns(region: "us-east-1")
    limits
    Aws.config[:sesv2][:stub_responses][:list_email_identities] = {email_identities: []}
    original = Ses::Pace.method(:for)
    Ses::Pace.define_singleton_method(:for) { |_| raise ActiveRecord::StatementTimeout, "locked" }
    assert_equal "verified", Ses::Verifier.new(team: @team.reload).call.status
    Ses::Pace.define_singleton_method(:for, original)
    Ses::Verifier.new(team: @team).call
    assert_equal 14, @pace.reload.max_per_second
  ensure
    Ses::Pace.define_singleton_method(:for, original) if original
  end

  test "Amazon's limits are asked for with little patience" do
    clients = []
    limits
    original = Aws::SESV2::Client.method(:new)
    Aws::SESV2::Client.define_singleton_method(:new) { |*args, **options| original.call(*args, **options).tap { clients << it } }
    Ses::Pace.refresh(@team)
    assert_equal [[3, 5, 1]], clients.map { [it.config.http_open_timeout, it.config.http_read_timeout, it.config.retry_limit] }
  ensure
    Aws::SESV2::Client.singleton_class.send(:remove_method, :new)
  end
end
