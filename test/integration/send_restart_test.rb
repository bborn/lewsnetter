require "test_helper"
require "support/fake_ses"

# A deploy or a crash in the middle of a campaign: the rest of the list still
# gets it, by itself, and nobody gets it twice.
class SendRestartTest < ActionDispatch::IntegrationTest
  include FakeSes
  include ActiveJob::TestHelper

  def queue_adapter_for_test = ActiveJob::QueueAdapters::TestAdapter.new

  # What a worker leaves when it's killed while mailing @b.
  def cut_off(job: SendCampaignJob.new, after: 2.minutes)
    c = campaign
    ses do |email, _|
      next unless email == "b@example.com"
      c.deliveries.find_by(subscriber: @b).update_columns(status: "preparing")
      raise SystemExit
    end
    job.arguments = [c.id]
    assert_raises(SystemExit) { job.perform_now }
    c.reload
    c.update_columns(updated_at: after.ago)
    c.deliveries.update_all(created_at: after.ago)
    ses
    c
  end

  def stopping_after(calls)
    adapter = SendCampaignJob.queue_adapter
    counted = @calls
    adapter.define_singleton_method(:stopping?) { counted.size >= calls }
    yield
  ensure
    adapter.singleton_class.send(:remove_method, :stopping?)
  end

  test "a send that is told to stop finishes its email and hands the rest to a new job" do
    @team.update!(marketing_send_gap_hours: 24)
    c = campaign
    ses
    stopping_after(1) { SendCampaignJob.perform_now(c.id) }

    assert_equal [%w[a], "sending", [["a", "sent", nil]]], [@calls.map { it[0] }, c.reload.status, rows(c)]
    assert_equal [1, 0], c.stats.values_at("sent", "failed")
    assert_enqueued_jobs 1, only: SendCampaignJob
    # The people who are left weren't mailed, so their turn isn't used up.
    assert_equal [nil], Subscriber.where(id: [@b, @c]).distinct.pluck(:last_marketing_sent_at)

    perform_enqueued_jobs(only: SendCampaignJob)
    assert_equal [%w[a b c], "sent", 3, 0], [@calls.map { it[0] }, c.reload.status, *c.stats.values_at("sent", "failed")]
  end

  test "a send that is told to stop between two batches hands over too" do
    c = campaign
    ses
    with_batch_size(1) do
      stopping_after(2) { SendCampaignJob.perform_now(c.id) }
      perform_enqueued_jobs(only: SendCampaignJob)
    end
    assert_equal [%w[a b c], "sent", 3], [@calls.map { it[0] }, c.reload.status, c.stats["sent"]]
  end

  test "an older copy of the job can't take back a send it handed over" do
    c = campaign
    ses
    job = SendCampaignJob.new(c.id)
    stopping_after(1) { job.perform_now }
    perform_enqueued_jobs(only: SendCampaignJob) { SendCampaignJob.deserialize(job.serialize).perform_now }
    assert_equal [%w[a], "sending"], [@calls.map { it[0] }, c.reload.status]
  end

  test "a job that was cut off and started again carries on" do
    job = SendCampaignJob.new
    c = cut_off(job: job)
    mark = c.sending_job_id
    SendCampaignJob.deserialize(job.serialize).perform_now

    # The two copies have one job id, and must still tell their campaign apart.
    assert_not_equal mark, c.reload.sending_job_id
    assert_equal [%w[a b b c], "sent", 3, 0], [@calls.map { it[0] }, c.reload.status, *c.stats.values_at("sent", "failed")]
    assert_equal [%w[a sent], %w[b sent], %w[c sent]], rows(c).map { it.first(2) }
  end

  test "someone SES may have been mailing at the cut isn't mailed again" do
    job = SendCampaignJob.new
    c = cut_off(job: job)
    c.deliveries.find_by(subscriber: @b).update_columns(status: "sending")
    SendCampaignJob.deserialize(job.serialize).perform_now

    assert_equal [%w[a b c], "sent", 2, 1], [@calls.map { it[0] }, c.reload.status, *c.stats.values_at("sent", "failed")]
    assert_equal ["b", "failed", "unknown"], rows(c).second
  end

  test "a job that starts again right away waits until the old copy must be gone" do
    job = SendCampaignJob.new
    c = cut_off(job: job, after: 10.seconds)
    assert_enqueued_with(job: SendCampaignJob, args: [c.id]) { SendCampaignJob.deserialize(job.serialize).perform_now }
    assert_equal [%w[a b], "sending"], [@calls.map { it[0] }, c.reload.status]

    # Another copy of the job took it between the look and the claim.
    assert_not SendCampaignJob.deserialize(job.serialize).send(:claim_campaign, c, resume: true, from_scheduler: true)

    travel(2.minutes) { perform_enqueued_jobs(only: SendCampaignJob) }
    assert_equal [%w[a b b c], "sent"], [@calls.map { it[0] }, c.reload.status]
  end

  test "an old copy that is still alive leaves the campaign to the one that started again" do
    c = campaign
    job = SendCampaignJob.new(c.id)
    restarted = false
    ses do |email, _|
      next if restarted
      restarted = true
      c.reload.update_columns(updated_at: 2.minutes.ago)
      c.deliveries.update_all(created_at: 2.minutes.ago)
      SendCampaignJob.deserialize(job.serialize).perform_now
      nil
    end
    job.perform_now

    # a: its answer was still on its way when the second copy started.
    assert_equal %w[a b c], @calls.map { it[0] }
    assert_equal [%w[a sent], %w[b sent], %w[c sent]], rows(c).map { it.first(2) }
    assert_equal "sent", c.reload.status
  end

  test "another job leaves a campaign that is being sent alone" do
    c = cut_off
    [[false, false], [false, true], [true, true], [true, false]].each do |resume, from_scheduler|
      SendCampaignJob.perform_now(c.id, resume: resume, from_scheduler: from_scheduler)
    end
    assert_equal [%w[a b], "sending"], [@calls.map { it[0] }, c.reload.status]
  end

  test "a send whose worker died is picked up by the scheduler" do
    c = cut_off(after: 14.minutes)
    assert_no_enqueued_jobs { ScheduledCampaignDispatchJob.perform_now }
    assert_equal [%w[a b], "sending"], [@calls.map { it[0] }, c.reload.status]

    travel(2.minutes) { perform_enqueued_jobs { ScheduledCampaignDispatchJob.perform_now } }
    assert_equal [%w[a b b c], "sent", 3, 0], [@calls.map { it[0] }, c.reload.status, *c.stats.values_at("sent", "failed")]
  end

  test "a changed template, sender or segment, or a send from before this, waits for a person" do
    segment = @team.segments.create!(name: "All", definition: {"predicate" => "subscribed = 1"})
    {
      ->(_) { @sender.update!(name: "Other") } => SendCampaignJob::CHANGED,
      ->(c) { c.update_columns(segment_id: segment.id) } => SendCampaignJob::CHANGED,
      ->(c) { c.update_columns(sending_version: nil) } => SendCampaignJob::CUT_OFF
    }.each do |change, reason|
      [true, false].each do |started_again|
        @calls.clear
        job = SendCampaignJob.new
        c = cut_off(job: job, after: 20.minutes)
        change.call(c)
        if started_again
          SendCampaignJob.deserialize(job.serialize).perform_now
        else
          perform_enqueued_jobs { ScheduledCampaignDispatchJob.perform_now }
        end
        assert_equal [%w[a b], "failed", nil, reason],
          [@calls.map { it[0] }, c.reload.status, c.resume_at, c.stats["blocked_reason"]]

        SendCampaignJob.perform_now(c.id, resume: true)
        assert_equal ["sent", nil], [c.reload.status, c.stats["blocked_reason"]]
        @sender.update!(name: "Sender")
      end
    end
  end

  test "a send that keeps bringing down its worker is left for a person" do
    c = cut_off(after: 20.minutes)
    ses { raise SystemExit }
    tries = 0
    until c.reload.failed? || tries > 9
      tries += 1
      begin
        perform_enqueued_jobs { ScheduledCampaignDispatchJob.perform_now }
      rescue SystemExit
        c.deliveries.where(status: "sending").update_all(status: "preparing")
        c.reload.update_columns(updated_at: 20.minutes.ago)
        c.deliveries.update_all(created_at: 20.minutes.ago)
      end
    end
    assert_equal ["failed", nil, SendCampaignJob::KEEPS_STOPPING], [c.status, c.resume_at, c.stats["blocked_reason"]]
    assert_equal SendCampaignJob::RESUME_WAITS.size + 1, tries

    ses
    SendCampaignJob.perform_now(c.id, resume: true)
    assert_equal ["sent", 3], [c.reload.status, c.stats["sent"]]
  end

  test "the email compiler being down doesn't let an old or changed send start by itself" do
    [->(c) { c.update_columns(sending_version: nil, created_at: 1.year.ago, updated_at: 1.year.ago) }, ->(_) { @sender.update!(name: "Other") }].each do |change|
      @calls.clear
      c = cut_off(after: 20.minutes)
      change.call(c)
      with_compiler_down { perform_enqueued_jobs { ScheduledCampaignDispatchJob.perform_now } }
      assert_equal ["failed", nil], [c.reload.status, c.resume_at]
      travel(6.minutes) { perform_enqueued_jobs { ScheduledCampaignDispatchJob.perform_now } }
      assert_equal [%w[a b], "failed"], [@calls.map { it[0] }, c.reload.status]
    end
  end

  test "the email compiler being down only delays an unchanged send" do
    c = cut_off(after: 20.minutes)
    with_compiler_down { perform_enqueued_jobs { ScheduledCampaignDispatchJob.perform_now } }
    assert_equal ["failed", true], [c.reload.status, c.resume_at.present?]
    travel(6.minutes) { perform_enqueued_jobs { ScheduledCampaignDispatchJob.perform_now } }
    assert_equal ["sent", 3], [c.reload.status, c.stats["sent"]]
  end

  test "a worker that dies while SES has the email doesn't use up the whole list" do
    30.times { |n| @team.subscribers.create!(email: "y#{n}@example.com", external_id: "y#{n}", subscribed: true) }
    c = cut_off(after: 20.minutes)
    @calls.clear
    ses { raise SystemExit }
    10.times do
      break if c.reload.failed?
      begin
        perform_enqueued_jobs { ScheduledCampaignDispatchJob.perform_now }
      rescue SystemExit
        c.reload.update_columns(updated_at: 20.minutes.ago)
        c.deliveries.update_all(created_at: 20.minutes.ago)
      end
    end
    assert_equal ["failed", SendCampaignJob::KEEPS_STOPPING], [c.status, c.stats["blocked_reason"]]
    assert_equal SendCampaignJob::RESUME_WAITS.size, @calls.size

    # A fresh start counts from the beginning.
    c.update!(status: "draft")
    ses
    SendCampaignJob.perform_now(c.id)
    assert_equal ["sent", [false, false]], [c.reload.status, %w[automatic_resumes handled_at_resume].map { c.stats.key?(it) }]
  end

  test "a handed-over job doesn't send a campaign its author took back" do
    c = campaign
    ses
    stopping_after(1) { SendCampaignJob.perform_now(c.id) }
    @sender.update!(name: "Other")
    # The app is down for a while, and then the scheduler is first.
    c.reload.update_columns(updated_at: 16.minutes.ago)
    c.deliveries.update_all(created_at: 16.minutes.ago)
    SendCampaignJob.perform_now(c.id, resume: true, from_scheduler: true)
    assert_equal ["failed", SendCampaignJob::CHANGED], [c.reload.status, c.stats["blocked_reason"]]

    c.update!(status: "draft", subject: "Half fin")
    perform_enqueued_jobs(only: SendCampaignJob)
    assert_equal [%w[a], "draft"], [@calls.map { it[0] }, c.reload.status]
  end

  test "after a person's Resume, the next restart compares with what they resumed" do
    job = SendCampaignJob.new
    c = cut_off(job: job, after: 20.minutes)
    @sender.update!(name: "Other")
    SendCampaignJob.deserialize(job.serialize).perform_now
    ses { |email, _| raise SystemExit if email == "c@example.com" }
    resumed = SendCampaignJob.new(c.id, resume: true)
    assert_raises(SystemExit) { resumed.perform_now }
    c.reload.update_columns(updated_at: 2.minutes.ago)
    c.deliveries.where(status: "sending").update_all(status: "preparing")
    c.deliveries.update_all(created_at: 2.minutes.ago)
    ses
    SendCampaignJob.deserialize(resumed.serialize).perform_now
    assert_equal ["sent", 3], [c.reload.status, c.stats["sent"]]
  end

  test "a worker that starts while the app says it's stopping sends anyway" do
    c = campaign
    ses
    stopping_after(0) { SendCampaignJob.perform_now(c.id) }
    assert_equal ["sent", 3], [c.reload.status, c.stats["sent"]]
    assert_no_enqueued_jobs only: SendCampaignJob
  end

  test "someone a woken-up run was turned away for after the campaign finished is shown as failed" do
    c = campaign
    ses do |email, _|
      next unless email == "a@example.com"
      c.class.where(id: c.id).update_all(status: "sent", sending_job_id: "another")
      TOO_FAST
    end
    SendCampaignJob.perform_now(c.id)
    assert_equal [["a", "failed", "refused"]], rows(c)
    assert_equal Delivery::NOT_REACHED, c.deliveries.first.error_message
  end

  test "someone left preparing by a run that died after the campaign finished is shown as failed" do
    c = campaign
    ses
    SendCampaignJob.perform_now(c.id)
    row = c.deliveries.first
    row.update_columns(status: "preparing", ses_message_id: nil)
    ScheduledCampaignDispatchJob.perform_now
    assert row.reload.status == "preparing", "the run that has it may still be alive"
    travel 2.hours do
      row.update_columns(created_at: 5.minutes.ago)
      ScheduledCampaignDispatchJob.perform_now
      assert row.reload.status == "preparing", "the run that has it may still be alive"
      row.update_columns(created_at: 2.hours.ago)
      ScheduledCampaignDispatchJob.perform_now
    end
    assert_equal %w[failed refused], row.reload.values_at(:status, :failure_kind)
    assert_equal 2, c.deliveries.sent.count
  end

  test "people another run mailed at the same time are counted" do
    c = campaign
    ses do |email, _|
      c.deliveries.create!(subscriber: @c, status: "sent", ses_message_id: "other", sent_at: Time.current) if email == "a@example.com"
      nil
    end
    SendCampaignJob.perform_now(c.id)
    assert_equal [%w[a b], 3], [@calls.map { it[0] }, c.reload.stats["sent"]]
  end

  test "a send that gets a little further each time isn't given up on" do
    more = (1..5).map { |n| @team.subscribers.create!(email: "z#{n}@example.com", external_id: "z#{n}", subscribed: true) }
    c = cut_off(after: 20.minutes)
    ses { |email, _| raise SystemExit if (@calls.size % 2).zero? }
    20.times do
      break if c.reload.sent?
      begin
        perform_enqueued_jobs { ScheduledCampaignDispatchJob.perform_now }
      rescue SystemExit
        c.deliveries.where(status: "sending").update_all(status: "preparing")
        c.reload.update_columns(updated_at: 20.minutes.ago)
        c.deliveries.update_all(created_at: 20.minutes.ago)
      end
    end
    assert_equal ["sent", 3 + more.size], [c.reload.status, c.stats["sent"]]
  end

  test "a cut-off send that is no longer valid isn't tried every minute" do
    c = cut_off(after: 20.minutes)
    c.update_columns(subject: "")
    2.times { perform_enqueued_jobs { ScheduledCampaignDispatchJob.perform_now } }
    assert_equal [%w[a b], "failed", nil], [@calls.map { it[0] }, c.reload.status, c.resume_at]
    assert_match(/Subject/, c.stats["blocked_reason"])
  end

  test "someone SES turned away for a stalled run stays on the list of a campaign that finished" do
    c = campaign
    ses do |email, try|
      next unless email == "a@example.com"
      # The run that took over reached the end of the list and closed a's row.
      c.deliveries.settle_interrupted! if try == 1
      "TooManyRequestsException"
    end
    SendCampaignJob.perform_now(c.id)
    assert_equal ["a", "failed", "unknown"], rows(c).first
  end

  test "two runs that each reach the same address mail it once" do
    twin = @team.subscribers.create!(email: "x@example.com", external_id: "twin", subscribed: true)
    # Saved before addresses were lowercased.
    Subscriber.where(id: twin.id).update_all(["email = ?", Subscriber.type_for_attribute("email").cast_type.serialize("C@example.com")])
    c = campaign
    ses do |email, _|
      # The other run has just started on the twin.
      c.deliveries.create!(subscriber: twin, status: "sending") if email == "a@example.com"
      nil
    end
    SendCampaignJob.perform_now(c.id)
    # The twin's own turn is a duplicate too: this run knows @c has the address.
    assert_equal [%w[a b], 2], [@calls.map { it[0] }, c.reload.stats["duplicates"]]
    assert_not c.deliveries.exists?(subscriber: @c)
  end

  test "of two runs on one address, the row that came first is mailed" do
    twin = @team.subscribers.create!(email: "x@example.com", external_id: "twin", subscribed: true)
    twin.update_columns(email: "c@example.com")
    c = campaign
    older = c.deliveries.create!(subscriber: @c, status: "preparing")
    newer = c.deliveries.create!(subscriber: twin, status: "preparing")
    assert_not SesSender.send(:address_taken?, older, @c)
    assert SesSender.send(:address_taken?, newer, twin)
  end

  private

  def with_compiler_down
    original = CampaignSendCheck.instance_method(:problem)
    CampaignSendCheck.define_method(:problem) { CampaignSendCheck::COMPILER_DOWN }
    yield
  ensure
    CampaignSendCheck.define_method(:problem, original)
  end

  def with_batch_size(size)
    original = SendCampaignJob::BATCH_SIZE
    silence_warnings { SendCampaignJob.const_set(:BATCH_SIZE, size) }
    yield
  ensure
    silence_warnings { SendCampaignJob.const_set(:BATCH_SIZE, original) }
  end
end
