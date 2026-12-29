# frozen_string_literal: true

# An address of a picture that a person said yes to, by pressing Use it in the
# email editor or by putting it in an email there themselves. Until then a
# picture from outside waits: nothing loads it and the email can't be sent.
#
# It counts for that exact address, query string included, never for the site.
# An address with a merge tag counts only for the email it was accepted in.
#
# When an email gives a name in the address another value, the yes doesn't
# count there (EmailBlocks.held_pictures).
#
# Only the editor's own requests, signed in as a person, may write these. No
# tool may.
class AcceptedPicture < ApplicationRecord
  # CampaignRenderer also fills in tags that are URL-encoded.
  MERGE_TAG = /\{[{%]|%7B%7B/i
  # What the block rules take for a picture (imageOk in email_blocks/document.js).
  # On one line, so what a person is shown is all of it.
  ADDRESS = /\A(https:\/\/[^\s"<>]|\{[{%])[^[:cntrl:]]*\z/i
  UPLOAD = %r{\Ahttps://[^/?#]+/e/([^/?#]+)\z}

  belongs_to :team
  belongs_to :campaign, optional: true
  belongs_to :user, optional: true

  validates :address, format: {with: ADDRESS}, length: {maximum: 10_000}
  before_validation { self.digest = self.class.digest(address) }

  def self.digest(address) = Digest::SHA256.hexdigest(address.to_s)

  def self.accept(campaign, address, user:)
    find_or_create_by(team: campaign.team, campaign: (campaign if address.match?(MERGE_TAG)), digest: digest(address)) do |picture|
      picture.address = address
      picture.user = user
    end
  end

  # Which of these a person still has to say yes to before the campaign may use
  # them. Pictures uploaded to the team and its logo never wait.
  def self.waiting(campaign, addresses)
    return [] if addresses.empty?

    team = campaign.team or return addresses
    known = where(team: team, campaign_id: [nil, campaign.id].uniq, digest: addresses.map { |address| digest(address) }).pluck(:digest).to_set
    logos = [team.brand_kit&.logo_url, team.brand_kit&.logo_dark_url]
    addresses.reject { |address| known.include?(digest(address)) || logos.include?(address) || uploaded?(team, address) }
  end

  # The whole address has to be the one we gave the picture.
  def self.uploaded?(team, address)
    token = address[UPLOAD, 1] or return false
    image = EmailImage.find_by_token(token)
    image.present? && image.team_id == team.id && image.public_url == address
  end
end
