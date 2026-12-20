require "test_helper"

class SendWindowTest < ActiveSupport::TestCase
  setup do
    @team = create(:team)
    @team.update!(send_window_enabled: true, send_window_time_zone: "America/Chicago")
    @subscriber = @team.subscribers.create!(email: "reader@example.com", external_id: "reader")
    @window = SendWindow.new(@team)
  end

  def chicago(*args) = ActiveSupport::TimeZone["America/Chicago"].local(*args)

  test "disabled changes nothing" do
    @team.update!(send_window_enabled: false)
    sunday = chicago(2026, 12, 20, 15, 11)
    assert_equal sunday, SendWindow.new(@team).next_allowed_at(@subscriber, at: sunday)
  end

  test "a Sunday afternoon is held to Monday 8:00 local" do
    sunday = chicago(2026, 12, 20, 15, 11)
    assert_equal chicago(2026, 12, 21, 8), @window.next_allowed_at(@subscriber, at: sunday)
  end

  test "a moment inside the window is untouched" do
    tuesday = chicago(2026, 12, 22, 10, 30)
    assert_equal tuesday, @window.next_allowed_at(@subscriber, at: tuesday)
  end

  test "before start waits for start, after end waits for the next allowed day" do
    assert_equal chicago(2026, 12, 22, 8), @window.next_allowed_at(@subscriber, at: chicago(2026, 12, 22, 6))
    assert_equal chicago(2026, 12, 23, 8), @window.next_allowed_at(@subscriber, at: chicago(2026, 12, 22, 18))
    assert_equal chicago(2026, 12, 21, 8), @window.next_allowed_at(@subscriber, at: chicago(2026, 12, 18, 20) + 2.days)
  end

  test "the subscriber's zone is preferred" do
    @subscriber.update!(custom_attributes: {"timezone" => "Europe/London"})
    # Monday 07:30 London is still before the window there.
    at = ActiveSupport::TimeZone["Europe/London"].local(2026, 12, 21, 7, 30)
    assert_equal ActiveSupport::TimeZone["Europe/London"].local(2026, 12, 21, 8),
      @window.next_allowed_at(@subscriber, at: at)

    @subscriber.update!(custom_attributes: {"time_zone" => "Asia/Tokyo"})
    assert_equal "Asia/Tokyo", @window.zone_for(@subscriber).tzinfo.name
  end

  test "an invalid subscriber zone falls back to the team zone" do
    @subscriber.update!(custom_attributes: {"timezone" => "Mars/Olympus"})
    assert_equal "America/Chicago", @window.zone_for(@subscriber).tzinfo.name
    @subscriber.update!(custom_attributes: {"timezone" => 42})
    assert_equal "America/Chicago", @window.zone_for(@subscriber).tzinfo.name
  end

  test "without a window zone it uses the team zone, then UTC" do
    @team.update!(send_window_time_zone: nil, time_zone: "Pacific Time (US & Canada)")
    assert_equal "America/Los_Angeles", SendWindow.new(@team).zone_for(@subscriber).tzinfo.name
    @team.update!(time_zone: nil)
    assert_equal 0, SendWindow.new(@team).zone_for(@subscriber).utc_offset
  end

  test "an end hour of 24 runs to midnight" do
    @team.update!(send_window_end_hour: 24)
    assert_equal chicago(2026, 12, 22, 23, 59), @window.next_allowed_at(@subscriber, at: chicago(2026, 12, 22, 23, 59))
  end

  test "DST: Monday 8:00 local lands right on both sides of a clock change" do
    # US spring forward: Sunday 2027-03-14. Friday evening before -> Monday 8:00 CDT (UTC-5).
    friday = chicago(2027, 3, 12, 19)
    monday = @window.next_allowed_at(@subscriber, at: friday)
    assert_equal chicago(2027, 3, 15, 8), monday
    assert_equal 13, monday.utc.hour
    # Fall back: Sunday 2027-11-07. Monday 8:00 CST (UTC-6).
    friday = chicago(2027, 11, 5, 19)
    monday = @window.next_allowed_at(@subscriber, at: friday)
    assert_equal chicago(2027, 11, 8, 8), monday
    assert_equal 14, monday.utc.hour
  end

  test "DST: a window starting in the skipped hour still resolves" do
    @team.update!(send_window_days: [0, 1, 2, 3, 4, 5, 6], send_window_start_hour: 2, send_window_end_hour: 5)
    at = chicago(2027, 3, 14, 0, 30) # before the 2:00 jump
    result = SendWindow.new(@team).next_allowed_at(@subscriber, at: at)
    assert result > at
    assert_equal chicago(2027, 3, 14, 3), result # 2:00 doesn't exist; 3:00 CDT does
  end

  test "team validation rejects bad windows" do
    refute @team.update(send_window_start_hour: 18, send_window_end_hour: 8)
    refute Team.find(@team.id).update(send_window_time_zone: "Nope/Nowhere")
    refute Team.find(@team.id).update(send_window_days: [])
    refute Team.find(@team.id).update(send_window_days: [7])
  end
end
