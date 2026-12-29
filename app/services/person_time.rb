# Dates as one person types and reads them: in their own time zone, else their
# team's, else UTC. Times are stored in UTC, so a teammate somewhere else sees
# the same moment on their own clock.
class PersonTime
  # What <input type="datetime-local"> sends.
  LOCAL = /\A(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d)(?::(\d\d))?\z/

  attr_reader :zone, :source

  def initialize(user:, team:)
    zones = {person: user&.time_zone, team: team&.time_zone}.transform_values { ActiveSupport::TimeZone[it] if it.present? }
    @source, @zone = zones.compact.first || [:none, ActiveSupport::TimeZone["UTC"]]
  end

  # When the clocks change, a time can happen twice or not at all that day.
  # Neither is ever read as earlier than the person meant: of two it is the
  # second, and one that is skipped counts on from before the change.
  # Raises ArgumentError when it isn't a date.
  def parse(text)
    return if text.blank?
    return Time.iso8601(text).in_time_zone(zone) unless (parts = LOCAL.match(text))

    clock = Time.utc(*parts.captures.compact.map(&:to_i))
    offset = offsets_at(clock).min || zone.tzinfo.period_for(clock - 1.day).observed_utc_offset
    (clock - offset).in_time_zone(zone)
  end

  # For the form field, which has no seconds.
  def input_value(time) = time&.in_time_zone(zone)&.strftime("%Y-%m-%dT%H:%M")

  # "Jan 5, 9:00 AM", with the year when it isn't within the next months.
  def long(time)
    far = (time - Time.current).abs > 300.days
    time.in_time_zone(zone).strftime(far ? "%b %-d, %Y, %-l:%M %p" : "%b %-d, %-l:%M %p")
  end

  # For lists, where the zone's full name doesn't fit. Many zones have no
  # letters of their own, only "+08", which reads as part of the time.
  def short(time)
    name = time.in_time_zone(zone).zone
    "#{long(time)} #{name.sub(/\A(?=[+-])/, "GMT")}"
  end

  # Which of the two it is, for a time that happens twice that day.
  def twice_note(time)
    local = time.in_time_zone(zone)
    offsets = offsets_at(Time.utc(local.year, local.month, local.day, local.hour, local.min, local.sec))
    return if offsets.size < 2

    which = (local.utc_offset == offsets.min) ? "second" : "first"
    "#{local.strftime("%-l:%M %p")} happens twice that day, because the clocks go back. This is the #{which} one."
  end

  private

  def offsets_at(clock) = zone.tzinfo.periods_for_local(clock).map(&:observed_utc_offset)
end
