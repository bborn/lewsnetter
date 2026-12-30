require "test_helper"
require Rails.root.join("db/migrate/20261230160000_count_automatic_replies_as_delivered")

class CountAutomaticRepliesAsDeliveredTest < ActiveSupport::TestCase
  setup do
    @team = create(:team)
    @campaign = @team.campaigns.create!(subject: "Hi", body_markdown: "Hello", status: "sent")
    @sent, @bounced = 3.days.ago.floor, 2.days.ago.floor
  end

  test "rows of automatic replies say delivered, and the rest stay as they are" do
    reply = {bounce_type: "Transient", bounce_subtype: "AutoReply", bounced_at: @bounced}
    known = row(status: "bounced", delivered_at: @sent, opened_at: @bounced, **reply)
    unknown = row(status: "bounced", **reply)
    complained = row(status: "complained", complained_at: @bounced, **reply)
    others = [
      row(status: "bounced", bounced_at: @bounced, bounce_type: "Transient", bounce_subtype: "General"),
      row(status: "bounced", bounced_at: @bounced, bounce_type: "Transient"),
      row(status: "bounced", bounced_at: @bounced, bounce_type: "Permanent", bounce_subtype: "General"),
      row(status: "delivered", delivered_at: @sent),
      row(status: "sent")
    ]
    before = others.map(&:attributes)

    2.times { migrate }

    [known, unknown, complained].each do |delivery|
      assert_equal [nil, nil, nil], delivery.reload.values_at(:bounced_at, :bounce_type, :bounce_subtype)
    end
    assert_equal ["delivered", @sent, @bounced], known.values_at(:status, :delivered_at, :opened_at)
    assert_equal ["delivered", @bounced], unknown.values_at(:status, :delivered_at)
    assert_equal "complained", complained.status
    assert_equal before, others.map { it.reload.attributes }
  end

  test "only suppressions that came from automatic replies are lifted" do
    suppress("away@example.com", "repeated_soft_bounce", "AutoReply")
    kept = [
      suppress("full@example.com", "repeated_soft_bounce", "MailboxFull"),
      suppress("general@example.com", "repeated_soft_bounce", "General"),
      suppress("nobody@example.com", "repeated_soft_bounce", "Transient"),
      suppress("gone@example.com", "hard_bounce", "General"),
      suppress("byhand@example.com", "manual", nil)
    ]
    migrate
    assert_equal kept, @team.suppressions.order(:id).to_a
  end

  private

  def migrate = ActiveRecord::Migration.suppress_messages { CountAutomaticRepliesAsDelivered.new.up }

  def row(**attributes)
    @count = @count.to_i + 1
    subscriber = @team.subscribers.create!(email: "s#{@count}@example.com", external_id: "s#{@count}", subscribed: true)
    @campaign.deliveries.create!(subscriber:, ses_message_id: "m#{@count}", sent_at: @sent, **attributes)
  end

  def suppress(email, reason, source) = Suppression.suppress(team: @team, email:, reason:, source:)
end
