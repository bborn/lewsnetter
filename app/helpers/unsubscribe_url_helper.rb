# Compute the canonical unsubscribe URL for a subscriber.
#
# This is intentionally a PORO module — NOT an ActionView helper — so it can
# be called from both ApplicationMailer (instance method context) AND
# CampaignRenderer (service object context) without dragging in route helper
# baggage. The hostname is per-team (Team::SesConfiguration#unsubscribe_host)
# with a fallback to the app-wide default.
#
# `host_for` is the SINGLE host-resolver for everything that puts an absolute
# link in an outbound campaign email — the unsubscribe link, the open-tracking
# pixel, and the click-tracking redirect. Keeping it here (rather than three
# copies across UnsubscribeUrlHelper / CampaignRenderer / ApplicationMailer)
# means a team's branded email subdomain is decided in exactly one place.
#
# The token is a Rails signed GlobalID with purpose "unsubscribe". It never
# expires: people open old emails, the law wants the link to work for at least
# 30 days (60 in Canada), and a mail app that posts to it tells its user it
# worked whatever we answer. All it can do is unsubscribe that one person.
module UnsubscribeUrlHelper
  # Links sent before this change carry a 30-day expiry. The verifier reads
  # tokens through this, which drops it. The signature is checked first.
  module IgnoreExpiry
    def self.dump(value) = JSON.generate(value)

    def self.load(json)
      JSON.parse(json).tap { |token| token["_rails"].delete("exp") if token["_rails"].is_a?(Hash) }
    end
  end

  # The subscriber a link was made for, nil when the token isn't one of ours.
  def self.find_subscriber(token)
    key = Rails.application.key_generator.generate_key("signed_global_ids")
    verifier = GlobalID::Verifier.new(key, serializer: IgnoreExpiry)
    GlobalID::Locator.locate_signed(token.to_s, for: "unsubscribe", only: Subscriber, verifier: verifier)
  rescue
    nil
  end

  # Resolves the hostname all of this team's outbound email links should use.
  #
  # If the team has configured a branded unsubscribe subdomain (a CNAME to the
  # Lewsnetter app, e.g. "email.example.com"), every email link — unsub,
  # open pixel, click redirect — uses it so the whole message shares one host
  # aligned with the From: domain. Otherwise the team gets a name under
  # CUSTOMER_DOMAIN if the install has that setting, and the app-wide default
  # (BASE_URL → action_mailer.default_url_options[:host]) if it doesn't.
  #
  # @param team [Team] the sending team
  # @param default_host [String, nil] fallback hostname; if nil we read
  #   Rails.application.config.action_mailer.default_url_options[:host]
  # @return [String] a bare hostname (no scheme), e.g. "email.example.com"
  def self.host_for(team:, default_host: nil)
    team_host = team&.ses_configuration&.unsubscribe_host.presence || team&.customer_host
    team_host.presence ||
      default_host.presence ||
      Rails.application.config.action_mailer.default_url_options&.dig(:host)
  end

  # Every host this team's links have used, and the app's own.
  def self.hosts_for(team:)
    [*LinkHost.where(team: team).pluck(:host), host_for(team: team), host_for(team: nil)].compact_blank.map(&:downcase).uniq
  end

  # @param subscriber [Subscriber] the recipient
  # @param default_host [String, nil] fallback hostname; if nil we read
  #   Rails.application.config.action_mailer.default_url_options[:host]
  # @return [String] e.g. "https://email.example.com/unsubscribe/<sgid>"
  def self.url_for(subscriber:, default_host: nil)
    host = host_for(team: subscriber.team, default_host: default_host)

    # Test-send + preview paths render with an in-memory Subscriber.new (no
    # id), but SGID requires a persisted model. Return a visibly-fake URL the
    # author recognizes as "this is a preview, not a live unsubscribe link".
    unless subscriber.persisted?
      return "https://#{host}/unsubscribe/preview-only"
    end

    token = subscriber.to_sgid(for: "unsubscribe", expires_in: nil).to_s
    "https://#{host}/unsubscribe/#{token}"
  end
end
