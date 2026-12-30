require "test_helper"

class AutomaticRepliesBackfillTest < ActiveSupport::TestCase
  REPLY = {bounce_type: "Transient", bounce_subtype: "AutoReply"}
  FULL = {bounce_type: "Transient", bounce_subtype: "MailboxFull"}
  UNKNOWN = {bounce_type: "Transient", bounce_subtype: "General"}

  setup do
    @team = create(:team)
    @campaigns = Array.new(4) { @team.campaigns.create!(subject: "Hi", body_markdown: "Hello", status: "sent") }
    @sent, @bounced = 9.days.ago.floor, 8.days.ago.floor
  end

  test "rows of automatic replies say delivered, and the rest stay as they are" do
    known = row(status: "bounced", delivered_at: @sent, opened_at: @bounced, bounced_at: @bounced, **REPLY)
    unknown = row(status: "bounced", bounced_at: @bounced, **REPLY)
    complained = row(status: "complained", complained_at: @bounced, bounced_at: @bounced, **REPLY)
    others = [
      row(status: "bounced", bounced_at: @bounced, **UNKNOWN),
      row(status: "bounced", bounced_at: @bounced, bounce_type: "Transient"),
      row(status: "bounced", bounced_at: @bounced, bounce_type: "Permanent", bounce_subtype: "General"),
      row(status: "delivered", delivered_at: @sent),
      row(status: "sent")
    ]
    before = others.map { it.reload.attributes }

    assert_equal({deliveries: 3, suppressions: 0}, run_it)
    assert_nil run_it

    [known, unknown, complained].each do |delivery|
      assert_equal [nil, nil, nil], delivery.reload.values_at(:bounced_at, :bounce_type, :bounce_subtype)
    end
    assert_equal ["delivered", @sent, @bounced], known.values_at(:status, :delivered_at, :opened_at)
    assert_equal ["delivered", @bounced], unknown.values_at(:status, :delivered_at)
    assert_equal "complained", complained.status
    assert_equal before, others.map { it.reload.attributes }
  end

  test "an address is lifted when its last bounces were not all real" do
    lifted = [[REPLY, REPLY, REPLY], [FULL, FULL, REPLY], [REPLY, FULL, FULL], [REPLY, UNKNOWN, FULL]].map { suppressed(*it) }
    kept = [
      suppressed(FULL, FULL, FULL),
      suppressed(UNKNOWN, UNKNOWN, UNKNOWN),
      # The reply was before the bounces that counted.
      suppressed(REPLY, FULL, FULL, FULL),
      # It was to an email that was on its way already.
      suppressed(FULL, FULL, FULL).tap { bounce(person(it), 3, REPLY) }
    ]
    assert_equal lifted.size, run_it[:suppressions]
    assert_equal kept, @team.suppressions.order(:id).to_a
  end

  test "the number of bounces it took then is what counts" do
    two = suppressed(REPLY, FULL, FULL, note: "Soft-bounced on 2 consecutive campaigns")
    run_it
    assert_equal [two], @team.suppressions.to_a
  end

  test "somebody who later bounced for good, complained or left stays suppressed" do
    [{subscribed: false, bounced_at: 1.day.ago}, {subscribed: false, complained_at: 1.day.ago}, {complained_at: 1.day.ago}, {bounced_at: 1.day.ago}, {subscribed: false}].each do |later|
      suppression = suppressed(REPLY, REPLY, REPLY)
      person(suppression).update!(later)
      run_it
      assert Suppression.exists?(suppression.id), later.inspect
    end
  end

  test "every row of the address has a say" do
    complained, bounces = suppressed(REPLY, REPLY, REPLY), suppressed(REPLY, REPLY, REPLY)
    twin(complained).update!(subscribed: false, complained_at: 1.day.ago)
    3.times { bounce(twin(bounces), it, FULL) }
    run_it
    assert_equal [complained, bounces], @team.suppressions.order(:id).to_a
  end

  test "other reasons, other teams and addresses without a subscriber are left alone" do
    kept = Suppression::REASONS.without("repeated_soft_bounce").map do |reason|
      suppressed(REPLY, REPLY, REPLY).tap { it.update!(reason:) }
    end
    kept << suppressed(REPLY, REPLY, REPLY).tap { person(it).destroy! }
    mine = suppressed(REPLY, REPLY, REPLY)
    kept << Suppression.create!(team: create(:team), email: mine.email, reason: "repeated_soft_bounce")
    run_it
    assert_equal kept.map(&:id), Suppression.order(:id).ids
  end

  test "all or nothing, and an error doesn't stop the boot" do
    suppression = suppressed(REPLY, REPLY, REPLY)
    Delivery.connection.execute("CREATE TRIGGER refuse BEFORE UPDATE ON deliveries BEGIN SELECT RAISE(ABORT, 'no'); END")
    assert_nil run_it
    assert Suppression.exists?(suppression.id)
    assert_equal 3, Delivery.where(REPLY).count

    Delivery.connection.execute("DROP TRIGGER refuse")
    assert_equal({deliveries: 3, suppressions: 1}, run_it)
  end

  test "the boot runs it" do
    row(status: "bounced", bounced_at: @bounced, **REPLY)
    Rails.application.load_tasks unless Rake::Task.task_defined?("app:boot_backfills")
    tasks = %w[app:boot_backfills ruby_llm:load_models encryption:rotate_from_public_keys_if_pending subscribers:encrypt_at_rest deliveries:correct_automatic_replies].map { Rake::Task[it] }
    tasks.each(&:reenable)
    # Seeding the models takes a while, and has nothing to do with this.
    tasks[1].instance_variable_set(:@already_invoked, true)
    output, = capture_io { tasks.first.invoke }
    assert_includes output, "1 deliveries corrected, 0 suppressions lifted"
    assert_equal 0, Delivery.where(REPLY).count
  ensure
    tasks&.each(&:reenable)
  end

  private

  def run_it = AutomaticRepliesBackfill.run

  # Oldest first. Suppressed the moment the last one came in.
  def suppressed(*kinds, note: "Soft-bounced on 3 consecutive campaigns")
    subscriber = subscribe
    kinds.each_with_index { |kind, number| bounce(subscriber, number, kind) }
    Suppression.create!(team: @team, email: subscriber.email, reason: "repeated_soft_bounce", source: kinds.last[:bounce_subtype],
      note:, suppressed_at: @sent + (kinds.size - 1).days + 1.minute)
  end

  def bounce(subscriber, number, kind)
    sent_at = @sent + number.days
    @campaigns[number].deliveries.create!(subscriber:, sent_at:, status: "bounced", bounced_at: sent_at + 10.seconds, **kind)
  end

  def person(suppression) = @team.subscribers.with_email(suppression.email).order(:id).first

  def twin(suppression) = @team.subscribers.with_email(suppression.email).order(:id).second || subscribe(email: suppression.email)

  def subscribe(email: nil)
    @count = @count.to_i + 1
    @team.subscribers.create!(email: email || "s#{@count}@example.com", external_id: "s#{@count}", subscribed: true)
  end

  def row(**attributes) = @campaigns.first.deliveries.create!(subscriber: subscribe, sent_at: @sent, **attributes)
end
