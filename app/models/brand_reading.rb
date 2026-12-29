# frozen_string_literal: true

# One look at a team's website, to suggest a brand kit. ReadBrandJob fills in
# `result`, the brand page asks until it's there, and nothing is changed until
# the person saves the kit. A team keeps only its latest one.
class BrandReading < ApplicationRecord
  STATUSES = %w[waiting done failed].freeze
  # Longer than a reading can take, for a job that was lost.
  GIVE_UP_AFTER = 2.minutes

  belongs_to :team

  # People type "example.com".
  normalizes :website, with: ->(website) { website.strip.then { |w| w.match?(%r{\A[a-z][a-z0-9+.-]*://}i) ? w : "https://#{w}" } }

  validates :website, length: {maximum: 500}
  validates :website, format: {with: %r{\Ahttps?://[^\s/]+\.[^\s/]\S*\z}i, message: "should look like example.com"}
  validates :status, inclusion: {in: STATUSES}

  def self.start(team, website)
    reading = team.brand_readings.new(website: website)
    return reading unless reading.save

    team.brand_readings.where.not(id: reading.id).delete_all
    ReadBrandJob.perform_later(reading)
    reading
  end

  def failed? = status == "failed" || (status == "waiting" && created_at < GIVE_UP_AFTER.ago)
end
