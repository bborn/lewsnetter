# The team's send window (teams.send_window_*): sequence steps only go out on
# allowed weekdays (0 = Sunday .. 6 = Saturday) from start hour up to, not
# including, end hour, in the recipient's time zone. Disabled means every
# moment is allowed.
#
# Recipient zone: the subscriber's "timezone" / "time_zone" custom attribute
# when it names a valid zone, else the team's window zone, else the team's
# own zone, else UTC.
class SendWindow
  ATTRIBUTE_KEYS = %w[timezone time_zone].freeze
  MAX_LOOKAHEAD_DAYS = 8

  attr_reader :team

  def initialize(team)
    @team = team
  end

  def enabled? = team.send_window_enabled? && days.any?

  # The earliest moment at or after `at` this subscriber may be emailed.
  # Returns `at` itself when it is already inside the window.
  def next_allowed_at(subscriber, at: Time.current)
    return at unless enabled?
    zone = zone_for(subscriber)
    local = at.in_time_zone(zone)

    MAX_LOOKAHEAD_DAYS.times do |offset|
      day = local.to_date + offset
      next unless days.include?(day.wday)
      window_start = zone.local(day.year, day.month, day.day, start_hour)
      window_end = end_of_window(zone, day)
      return window_start if local < window_start
      return at if local < window_end
    end
    at # unreachable with a valid window (days non-empty, start < end)
  end

  def zone_for(subscriber)
    attrs = subscriber&.custom_attributes
    if attrs.is_a?(Hash)
      ATTRIBUTE_KEYS.each do |key|
        zone = self.class.find_zone(attrs[key])
        return zone if zone
      end
    end
    fallback_zone
  end

  def fallback_zone
    self.class.find_zone(team.send_window_time_zone) ||
      self.class.find_zone(team.time_zone) ||
      ActiveSupport::TimeZone["UTC"]
  end

  def self.find_zone(name)
    return nil unless name.is_a?(String) && name.strip.present?
    ActiveSupport::TimeZone[name.strip]
  rescue ArgumentError, TZInfo::InvalidTimezoneIdentifier
    nil
  end

  private

  def days = Array(team.send_window_days).map(&:to_i)

  def start_hour = team.send_window_start_hour

  def end_of_window(zone, day)
    hour = team.send_window_end_hour
    return zone.local(day.year, day.month, day.day) + 1.day if hour >= 24
    zone.local(day.year, day.month, day.day, hour)
  end
end
