# frozen_string_literal: true

# How a team's block emails look: its name and logo, and `look`, which has the
# same shape as an email's own `theme` and says only what differs from the plain
# look (PLAIN in app/javascript/email_blocks/brand.js).
#
# Emails keep pointing at colors by role ("primary"), so a change here reaches
# every email that hasn't gone out yet.
#
# The postal address isn't here. It belongs to Team::SesConfiguration, because
# emails that aren't made of blocks need it too.
class BrandKit < ApplicationRecord
  # An address that can go in an email as it is: no quotes, markup or merge tags.
  PICTURE = %r{\Ahttps://[^\s"'<>{}\\]+\z}
  LOGO_WIDTHS = 40..400
  # Whether the logo itself is dark or light, which decides where it can be seen.
  TONES = %w[dark light mixed].freeze

  belongs_to :team

  normalizes :name, with: ->(name) { name.squish.presence }
  normalizes :logo_url, :logo_dark_url, :logo_tone, with: ->(value) { value.strip.presence }

  validates :name, length: {maximum: 100}
  validates :logo_url, :logo_dark_url, format: {with: PICTURE, message: "must be an address starting https://"}, length: {maximum: 2000}, allow_nil: true
  validates :logo_dark_url, absence: {message: "needs a main logo first"}, if: -> { logo_url.nil? }
  validates :logo_width, numericality: {only_integer: true, in: LOGO_WIDTHS}, allow_nil: true
  validates :logo_tone, inclusion: {in: TONES}, allow_nil: true
  validate :look_must_be_a_look, if: :look_changed?

  # The team's kit, or a blank one. Always ask here: BrandKit.new(team: team)
  # would also replace the saved kit on that team object with the blank one.
  def self.for(team) = team.brand_kit || new(team: team)

  # What the compiler and the editor take, without the address.
  def to_brand
    brand = look.symbolize_keys
    brand[:name] = name if name
    brand[:logo] = {src: logo_url, dark: logo_dark_url, width: logo_width, tone: logo_tone}.compact if logo_url
    brand
  end

  private

  def look_must_be_a_look
    @look_errors = {look => EmailBlocks.look_errors(look)} unless @look_errors&.key?(look)
    @look_errors[look].each { |message| errors.add(:look, message) }
  rescue EmailBlocks::Error => e
    Rails.logger.error("[BrandKit] look couldn't be checked: #{e.message}")
    errors.add(:look, "couldn't be checked just now. Try again in a minute.")
  end
end
