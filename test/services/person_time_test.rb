require "test_helper"

class PersonTimeTest < ActiveSupport::TestCase
  Zoned = Struct.new(:time_zone)

  def times(person, team = nil) = PersonTime.new(user: Zoned.new(person), team: Zoned.new(team))

  test "the person's time zone, then the team's, then UTC" do
    assert_equal ["Tokyo", :person], times("Tokyo", "London").then { [it.zone.name, it.source] }
    assert_equal ["London", :team], times("", "London").then { [it.zone.name, it.source] }
    assert_equal ["UTC", :none], times(nil).then { [it.zone.name, it.source] }
  end

  test "the same local time comes back from the form" do
    tokyo = times("Tokyo")
    at = tokyo.parse("2031-03-04T09:30")
    assert_equal Time.utc(2031, 3, 4, 0, 30), at
    assert_equal "2031-03-04T09:30", tokyo.input_value(at)
    assert_equal "2031-03-03T19:30", times("Eastern Time (US & Canada)").input_value(at), "a teammate sees the same moment"
    assert_nil tokyo.parse("")
    assert_nil tokyo.input_value(nil)
    assert_equal at, tokyo.parse("2031-03-04T00:30:00Z"), "a time that says its zone keeps it"
    ["soon", "2031-13-04T09:30"].each { |text| assert_raises(ArgumentError) { tokyo.parse(text) } }
  end

  # The clocks skip an hour.
  {"Eastern Time (US & Canada)" => ["2027-03-14T02:30", "2027-03-14T03:30"],
   "Berlin" => ["2027-03-28T02:15", "2027-03-28T03:15"],
   "Sydney" => ["2027-10-03T02:30", "2027-10-03T03:30"]}.each do |zone, (typed, meant)|
    test "a time that doesn't exist that day is later, never earlier, in #{zone}" do
      at = times(zone).parse(typed)
      assert_equal meant, times(zone).input_value(at)
      assert_equal at, times(zone).parse(meant)
      assert_nil times(zone).twice_note(at)
    end
  end

  {"Eastern Time (US & Canada)" => ["2027-11-07T01:30", Time.utc(2027, 11, 7, 6, 30)],
   "Berlin" => ["2027-10-31T02:30", Time.utc(2027, 10, 31, 1, 30)],
   "Sydney" => ["2027-04-04T02:30", Time.utc(2027, 4, 3, 16, 30)]}.each do |zone, (typed, second)|
    test "of a time that happens twice it is the second, and it says so, in #{zone}" do
      at = times(zone).parse(typed)
      assert_equal second, at
      assert_equal typed, times(zone).input_value(at)
      assert_match(/happens twice that day.*This is the second one\./, times(zone).twice_note(at))
      assert_match(/This is the first one\./, times(zone).twice_note(at - 1.hour))
      assert_nil times(zone).twice_note(at + 1.hour)
    end
  end

  test "labels say the year when it's far off, and lists the zone" do
    travel_to Time.utc(2026, 12, 29, 12) do
      ny = times("Eastern Time (US & Canada)")
      assert_equal "Jan 5, 9:00 AM", ny.long(Time.utc(2027, 1, 5, 14))
      assert_equal "Jan 5, 2028, 9:00 AM", ny.long(Time.utc(2028, 1, 5, 14))
      assert_equal "Jan 5, 9:00 AM EST", ny.short(Time.utc(2027, 1, 5, 14))
      assert_equal "Jan 5, 10:00 PM GMT+08", times("Singapore").short(Time.utc(2027, 1, 5, 14))
    end
  end
end
