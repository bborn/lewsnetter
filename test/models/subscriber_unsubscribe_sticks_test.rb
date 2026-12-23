require "test_helper"

# A person can hold several rows on a team (an import by email, a sync by
# external_id). Once they unsubscribe, a row created later for the same
# address must start unsubscribed, or the next campaign mails them again
# (issue #296).
class SubscriberUnsubscribeSticksTest < ActiveSupport::TestCase
  setup do
    @team = create(:team)
    @unsubscribed_at = 3.days.ago.change(usec: 0)
    @opted_out = @team.subscribers.create!(
      email: "jane@example.com", subscribed: false, unsubscribed_at: @unsubscribed_at
    )
  end

  test "a new row for an unsubscribed address starts unsubscribed" do
    row = @team.subscribers.create!(email: "jane@example.com", external_id: "app-1")

    assert_not row.reload[:subscribed]
    assert_equal @unsubscribed_at, row.unsubscribed_at
  end

  test "an explicit subscribed: true on create doesn't override the unsubscribe" do
    row = @team.subscribers.create!(email: "jane@example.com", external_id: "app-1", subscribed: true)
    assert_not row.reload[:subscribed]
  end

  test "matches the address whatever the capitals or whitespace" do
    row = @team.subscribers.create!(email: "  JANE@Example.com ", external_id: "app-1")
    assert_not row.reload[:subscribed]
  end

  test "matches a legacy row stored with capitals" do
    create_legacy_subscriber(@team, "Ann@Example.com", subscribed: false)

    row = @team.subscribers.create!(email: "ann@example.com", external_id: "app-2")
    assert_not row.reload[:subscribed]
  end

  test "an unsubscribed row without unsubscribed_at still counts" do
    @team.subscribers.create!(email: "bob@example.com", subscribed: false)

    row = @team.subscribers.create!(email: "bob@example.com", external_id: "app-3")
    assert_not row.reload[:subscribed]
    assert_nil row.unsubscribed_at
  end

  test "another team's unsubscribe doesn't carry over" do
    row = create(:team).subscribers.create!(email: "jane@example.com")
    assert row.reload[:subscribed]
  end

  test "a new row for an address with only subscribed rows starts subscribed" do
    @team.subscribers.create!(email: "sam@example.com")

    row = @team.subscribers.create!(email: "sam@example.com", external_id: "app-4")
    assert row.reload[:subscribed]
    assert_nil row.unsubscribed_at
  end

  test "a resubscribed address lets new rows start subscribed" do
    @opted_out.update!(subscribed: true)

    row = @team.subscribers.create!(email: "jane@example.com", external_id: "app-1")
    assert row.reload[:subscribed]
  end

  test "updating an existing row to subscribed: true still resubscribes it" do
    @opted_out.update!(subscribed: true)
    assert @opted_out.reload[:subscribed]
  end

  test "an earlier unsubscribed_at on a new row is kept" do
    earlier = 10.days.ago.change(usec: 0)
    row = @team.subscribers.create!(email: "jane@example.com", external_id: "app-1", unsubscribed_at: earlier)
    assert_equal earlier, row.reload.unsubscribed_at
  end
end
