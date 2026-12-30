require "test_helper"

class Subscribers::SyncTest < ActiveSupport::TestCase
  setup { @team = create(:team) }

  test "a source app can take somebody off and put them back" do
    reader = @team.subscribers.create!(email: "reader@example.com")

    assert_equal false, sync(reader, subscribed: false)
    refute reader.reload[:subscribed]
    assert_equal false, sync(reader, subscribed: true)
    assert reader.reload[:subscribed]
  end

  test "it can't when they left here on another row with that address" do
    reader = @team.subscribers.create!(email: "reader@example.com", subscribed: false)
    left_at = 2.days.ago.round
    @team.subscribers.create!(email: "reader@example.com", subscribed: false, unsubscribed_at: left_at)

    assert sync(reader, subscribed: true)
    refute reader.reload[:subscribed]
    assert_equal left_at, reader.unsubscribed_at
  end

  test "nor when the address is on the suppression list" do
    Suppression.suppress(team: @team, email: "reader@example.com", reason: "complaint")
    reader = @team.subscribers.create!(email: "reader@example.com", subscribed: false)

    assert sync(reader, subscribed: true)
    refute reader.reload[:subscribed]
    twin = @team.subscribers.new(email: "Reader@example.com", external_id: "new")
    assert sync(twin)
    refute twin.reload[:subscribed]
  end

  test "changing a row's email to an address that left takes the row off" do
    left_at = 2.days.ago.round
    @team.subscribers.create!(email: "gone@example.com", subscribed: false, unsubscribed_at: left_at)
    reader = @team.subscribers.create!(email: "reader@example.com")

    assert sync(reader, email: "Gone@example.com")
    refute reader.reload[:subscribed]
    assert_equal left_at, reader.unsubscribed_at
  end

  test "so does changing it to an address the source app itself had taken off" do
    @team.subscribers.create!(email: "off@example.com", subscribed: false)
    reader = @team.subscribers.create!(email: "reader@example.com")

    assert sync(reader, email: "off@example.com")
    refute reader.reload[:subscribed]
  end

  test "somebody who left stays off when their row has an address no lookup finds" do
    reader = create_legacy_subscriber(@team, "jAnE@example.com", subscribed: false, unsubscribed_at: 1.day.ago)

    assert sync(reader, subscribed: true)
    refute reader.reload[:subscribed]
  end

  test "somebody who left stays off under a new address" do
    reader = @team.subscribers.create!(email: "reader@example.com", subscribed: false, unsubscribed_at: 1.day.ago)

    assert sync(reader, email: "new@example.com", subscribed: true)
    assert_equal [false, "new@example.com"], [reader.reload[:subscribed], reader.email]
  end

  test "nor when they left on another row with the old address" do
    reader = @team.subscribers.create!(email: "reader@example.com", subscribed: false)
    @team.subscribers.create!(email: "reader@example.com", subscribed: false, complained_at: 1.day.ago)

    assert sync(reader, email: "new@example.com", subscribed: true)
    refute reader.reload[:subscribed]
  end

  test "another team's unsubscribe doesn't count" do
    create(:team).subscribers.create!(email: "reader@example.com", subscribed: false, unsubscribed_at: 1.day.ago)
    reader = @team.subscribers.create!(email: "reader@example.com", subscribed: false)

    assert_equal false, sync(reader, subscribed: true)
    assert reader.reload[:subscribed]
  end

  test "somebody who is subscribed isn't changed, whatever the other rows say" do
    @team.subscribers.create!(email: "reader@example.com", subscribed: false, unsubscribed_at: 1.day.ago)
    reader = @team.subscribers.create!(email: "reader@example.com", subscribed: false)
    reader.update_by_hand(subscribed: true)

    assert_equal false, sync(reader, subscribed: true, name: "Jane")
    assert reader.reload[:subscribed]
  end

  test "a sync that doesn't mention it isn't counted" do
    reader = @team.subscribers.create!(email: "reader@example.com", subscribed: false, unsubscribed_at: 1.day.ago)

    assert_equal false, sync(reader, name: "Jane")
    assert_equal false, sync(reader, subscribed: false)
  end

  test "a row without an email is still refused" do
    assert_raises(ActiveRecord::RecordInvalid) { sync(@team.subscribers.new, name: "Nobody") }
  end

  private

  def sync(subscriber, **attributes) = Subscribers::Sync.save!(subscriber, attributes)
end
