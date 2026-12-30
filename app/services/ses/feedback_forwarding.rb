# frozen_string_literal: true

module Ses
  # SES mails the sender a copy of every bounce, complaint and automatic reply
  # until that is turned off per identity. This does so for the team's own
  # identities, once bounces and complaints reach our webhook.
  #
  # SES keeps mailing them for email sent without a configuration set that
  # reports both, so other apps on the same AWS account lose nothing.
  # https://docs.aws.amazon.com/ses/latest/APIReference-V2/API_PutEmailIdentityFeedbackAttributes.html
  class FeedbackForwarding
    WEBHOOK_PATH = "/webhooks/ses/sns"

    # Setup must not fail, or wait, because of this.
    def self.turn_off_later(team, wait: nil)
      return unless topics(team).values.all?(&:present?)
      TurnOffFeedbackForwardingJob.set(**{wait: wait}.compact).perform_later(team)
    rescue => e
      Rails.logger.warn("[Ses::FeedbackForwarding] team=#{team.id} not queued: #{e.class}: #{e.message}")
    end

    def self.topics(team)
      config = team.ses_configuration
      {"BOUNCE" => config&.sns_bounce_topic_arn, "COMPLAINT" => config&.sns_complaint_topic_arn}
    end

    def initialize(team)
      @team = team
    end

    def turn_off
      @ses = Ses::ClientFor.call(@team)
      unless reported?
        Rails.logger.info("[Ses::FeedbackForwarding] team=#{@team.id} left on: bounces and complaints don't both reach #{own_hosts.join(" or ").presence || "this app, because BASE_URL isn't set"}")
        return
      end

      identities.each { turn_off_for(it) }
    rescue Aws::SESV2::Errors::TooManyRequestsException
      raise
    rescue Ses::ClientFor::NotConfigured, Aws::Errors::ServiceError => e
      # Usually keys that aren't allowed to. See docs/setup-ses.md.
      Rails.logger.info("[Ses::FeedbackForwarding] team=#{@team.id} left on: #{e.class}: #{e.message}")
    end

    private

    # Turned off without this, a bounce could go unnoticed: SES only sees that
    # there is a topic, not that nobody confirmed its subscription.
    def reported?
      topics = self.class.topics(@team)
      return false unless topics.values.all?(&:present?)

      destinations = @ses.get_configuration_set_event_destinations(configuration_set_name: SesSender.resolve_configuration_set_name(@team)).event_destinations
      topics.all? do |event, topic|
        destinations.any? { it.enabled && it.matching_event_types.include?(event) && it.sns_destination&.topic_arn == topic }
      end && topics.values.uniq.all? { confirmed?(it) }
    end

    def confirmed?(topic)
      @sns ||= Ses::ClientFor.sns_client_for(@team)
      @sns.list_subscriptions_by_topic(topic_arn: topic).any? do |page|
        page.subscriptions.any? { it.subscription_arn.to_s.start_with?("arn:") && our_webhook?(it.endpoint) }
      end
    end

    def our_webhook?(endpoint)
      uri = URI.parse(endpoint.to_s)
      uri.path == WEBHOOK_PATH && own_hosts.include?(uri.host)
    rescue URI::InvalidURIError
      false
    end

    def own_hosts = AllowedHosts::ADDRESS_SETTINGS.filter_map { |name| URI.parse(ENV[name]).host if ENV[name].present? }

    # An address that is an identity itself goes by its own setting, and any
    # other by its domain's. SES tells Jane@ from jane@, so addresses stay as
    # they are.
    def identities
      addresses = @team.sender_addresses.pluck(:email).map { it.to_s.strip }
      (addresses + addresses.map { it.split("@").last.to_s.downcase } + Team::SesDomain.where(team: @team).pluck(:domain)).compact_blank.uniq
    end

    def turn_off_for(identity)
      return unless @ses.get_email_identity(email_identity: identity).feedback_forwarding_status

      @ses.put_email_identity_feedback_attributes(email_identity: identity, email_forwarding_enabled: false)
      Rails.logger.info("[Ses::FeedbackForwarding] team=#{@team.id} turned off for an identity")
    rescue Aws::SESV2::Errors::NotFoundException
      nil
    end
  end
end
