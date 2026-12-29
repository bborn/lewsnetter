# A team that can send, and an Amazon SES that answers what the test says. It
# goes through the real AWS client, so `@calls` holds the addresses Amazon
# would have been asked to mail, `@tags` their message tags, `@waits` the
# seconds between tries, and `@slot_waits` the seconds each email waited for
# its turn (Ses::Pace).
module FakeSes
  extend ActiveSupport::Concern

  TOO_FAST = "TooManyRequestsException"
  NO_CONNECTION = Seahorse::Client::NetworkingError.new(Net::OpenTimeout.new("execution expired"))
  NO_ANSWER = Seahorse::Client::NetworkingError.new(Net::ReadTimeout.new)

  included do
    include Devise::Test::IntegrationHelpers

    setup do
      @user = create(:onboarded_user)
      @team = @user.current_team
      @team.update!(sequences_enabled: true)
      sign_in @user
      @team.create_ses_configuration!(encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "secret",
        region: "us-east-1", status: "verified")
      @sender = @team.sender_addresses.create!(email: "from@example.com", name: "Sender", verified: true, ses_status: "verified")
      @a, @b, @c = %w[a b c].map { |n| @team.subscribers.create!(email: "#{n}@example.com", external_id: n, subscribed: true) }
      @original_ses = Rails.application.config.ses_client
      Rails.application.config.ses_client = nil
      @original_aws = Aws.config[:sesv2]
      @calls = []
      @tags = {}
      @waits = waits = []
      @original_pause = SesSender.method(:pause)
      SesSender.define_singleton_method(:pause) { |seconds| waits << seconds }
      @slot_waits = slot_waits = []
      @original_slot_pause = Ses::Pace.method(:pause)
      Ses::Pace.define_singleton_method(:pause) { |seconds| slot_waits << seconds }
    end

    teardown do
      Rails.application.config.ses_client = @original_ses
      Aws.config[:sesv2] = @original_aws
      SesSender.define_singleton_method(:pause, @original_pause)
      Ses::Pace.define_singleton_method(:pause, @original_slot_pause)
    end
  end

  # Answers each send_email call with the block's result: an error, the
  # {message_id:} to accept it with, or anything else for "accepted". The block gets the address and how many
  # times that address has been tried, counting this one.
  def ses(&answer)
    calls = @calls
    tags = @tags
    Aws.config[:sesv2] = {stub_responses: {send_email: ->(context) do
      email = context.params[:destination][:to_addresses].first
      calls << email
      tags[email] = context.params[:email_tags].to_a.to_h { [it[:name], [it[:value]]] }
      result = answer&.call(email, calls.count(email))
      (result.is_a?(String) || result.is_a?(Exception)) ? result : {message_id: (result[:message_id] if result.is_a?(Hash)) || SecureRandom.uuid}
    end}}
  end

  def campaign(**attributes)
    @team.campaigns.create!(subject: "News", plain_text_only: true, body_markdown: "Hi#{self.class::EMAIL_FOOTER}",
      sender_address: @sender, all_subscribers_confirmed: true, **attributes)
  end

  def sequence_with(*subjects, **first_step)
    sequence = create(:sequence, team: @team, sender_address: @sender, status: "active")
    subjects.each_with_index do |subject, i|
      sequence.steps.create!(delay_minutes: 0, subject: subject, body_markdown: "Hi#{self.class::EMAIL_FOOTER}", **(i.zero? ? first_step : {}))
    end
    sequence
  end

  def rows(campaign) = campaign.deliveries.order(:subscriber_id).map { [it.subscriber.email[0], it.status, it.failure_kind] }
end
