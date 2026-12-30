require "test_helper"

class Ses::FeedbackForwardingTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  BOUNCES = "arn:aws:sns:us-east-1:123:bounces"
  COMPLAINTS = "arn:aws:sns:us-east-1:123:complaints"

  setup do
    @adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    @original = [Aws.config[:sesv2], Aws.config[:sns], ENV["BASE_URL"], ENV["APP_BASE_URL"]]
    ENV["BASE_URL"] = "https://mail.example.test"
    ENV["APP_BASE_URL"] = nil
    @team = create(:team)
    @team.create_ses_configuration!(region: "us-east-1", encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "secret",
      status: "verified", configuration_set_name: "news", sns_bounce_topic_arn: BOUNCES, sns_complaint_topic_arn: COMPLAINTS)
    @team.sender_addresses.create!(email: "Own@Shop.example", verified: true)
    @team.sender_addresses.create!(email: "hi@shop.example", verified: true)
    Team::SesDomain.create!(team: @team, domain: "other.example", status: "verified")
    @forwarding = {"Own@Shop.example" => true, "shop.example" => true, "other.example" => false}
    @destinations = [destination("BOUNCE", BOUNCES), destination("COMPLAINT", COMPLAINTS)]
    @subscriptions = {BOUNCES => [subscription], COMPLAINTS => [subscription]}
    @asked_for = []
    aws
  end

  teardown do
    ActiveJob::Base.queue_adapter = @adapter
    Aws.config[:sesv2], Aws.config[:sns], ENV["BASE_URL"], ENV["APP_BASE_URL"] = @original
  end

  test "turned off for the team's own identities once bounces and complaints reach the app" do
    turn_off
    assert_equal({"Own@Shop.example" => false, "shop.example" => false, "other.example" => false}, @forwarding)
    assert_equal %w[Own@Shop.example shop.example], @turned_off
    assert_equal ["news"], @asked_for.uniq

    turn_off
    assert_equal 2, @turned_off.size

    # A domain is the same in any spelling.
    @team.sender_addresses.find_by!(email: "hi@shop.example").destroy!
    @forwarding["shop.example"] = true
    turn_off
    assert_equal false, @forwarding["shop.example"]
  end

  test "one topic for both is enough" do
    @team.ses_configuration.update!(sns_complaint_topic_arn: BOUNCES)
    @destinations = [destination("BOUNCE", BOUNCES, "DELIVERY", "COMPLAINT")]
    turn_off
    assert_equal 2, @turned_off.size
  end

  test "stays on while a bounce or complaint could go unnoticed" do
    {
      "no complaint topic" => -> { @team.ses_configuration.update!(sns_complaint_topic_arn: nil) },
      "complaints aren't published" => -> { @destinations.pop },
      "publishing is switched off" => -> { @destinations.last[:enabled] = false },
      "they go to another topic" => -> { @destinations.last[:sns_destination] = {topic_arn: "arn:aws:sns:us-east-1:123:other"} },
      "they don't go to a topic" => -> { @destinations.last.delete(:sns_destination) },
      "nobody listens" => -> { @subscriptions[COMPLAINTS] = [] },
      "not confirmed yet" => -> { @subscriptions[COMPLAINTS] = [subscription(subscription_arn: "PendingConfirmation")] },
      "another app listens" => -> { @subscriptions[COMPLAINTS] = [subscription(endpoint: "https://other.example.test/webhooks/ses/sns")] },
      "another page listens" => -> { @subscriptions[COMPLAINTS] = [subscription(endpoint: "https://mail.example.test/other")] }
    }.each do |why, change|
      before = [@destinations.map(&:dup), @subscriptions.dup]
      change.call
      turn_off
      assert_empty @turned_off, why
      @destinations, @subscriptions = before
      @team.ses_configuration.update!(sns_complaint_topic_arn: COMPLAINTS)
    end
    turn_off
    assert_equal 2, @turned_off.size
  end

  test "the log says why it stays on" do
    @subscriptions[BOUNCES] = []
    assert_includes logged { turn_off }, "don't both reach mail.example.test"
    ENV["BASE_URL"] = nil
    assert_includes logged { turn_off }, "BASE_URL isn't set"
  end

  test "keys that aren't allowed to leave it on, without an error" do
    %i[get_configuration_set_event_destinations put_email_identity_feedback_attributes].each do |request|
      aws(request => "AccessDeniedException")
      assert_nothing_raised { turn_off }
      assert_empty @turned_off
    end
    aws
    Aws.config[:sns] = {stub_responses: {list_subscriptions_by_topic: "AuthorizationError"}}
    assert_nothing_raised { turn_off }
    assert_empty @turned_off
  end

  test "tries again when Amazon is too busy" do
    aws(put_email_identity_feedback_attributes: "TooManyRequestsException")
    assert_enqueued_with(job: TurnOffFeedbackForwardingJob, args: [@team]) { TurnOffFeedbackForwardingJob.perform_now(@team) }
  end

  test "asked for only with both topics, and never in the way" do
    assert_enqueued_with(job: TurnOffFeedbackForwardingJob, args: [@team]) { Ses::FeedbackForwarding.turn_off_later(@team) }
    @team.ses_configuration.update!(sns_bounce_topic_arn: "")
    assert_no_enqueued_jobs { Ses::FeedbackForwarding.turn_off_later(@team) }
    assert_no_enqueued_jobs { Ses::FeedbackForwarding.turn_off_later(create(:team)) }

    @team.ses_configuration.update!(sns_bounce_topic_arn: BOUNCES)
    original = TurnOffFeedbackForwardingJob.method(:set)
    TurnOffFeedbackForwardingJob.define_singleton_method(:set) { |*| raise ActiveRecord::StatementTimeout }
    assert_nothing_raised { Ses::FeedbackForwarding.turn_off_later(@team) }
  ensure
    TurnOffFeedbackForwardingJob.define_singleton_method(:set, original) if original
  end

  test "checking an address or a domain asks for it" do
    address = @team.sender_addresses.find_by!(email: "Own@Shop.example")
    by_domain = @team.sender_addresses.find_by!(email: "hi@shop.example")
    domain = Team::SesDomain.find_by!(team: @team)
    @forwarding["other.example"] = true
    checks = {
      -> { Ses::IdentityChecker.new(sender_address: address).call } => "Own@Shop.example",
      -> { Ses::IdentityChecker.new(sender_address: by_domain).call } => "shop.example",
      -> { Ses::DomainIdentityChecker.new(ses_domain: domain).call } => "other.example",
      -> { Ses::DomainIdentityCreator.new(ses_domain: domain).call } => "other.example"
    }
    checks.each do |check, identity|
      @status = "SUCCESS"
      @forwarding[identity] = true
      assert_enqueued_jobs(1, only: TurnOffFeedbackForwardingJob, &check)
      @forwarding[identity] = false
      assert_no_enqueued_jobs(only: TurnOffFeedbackForwardingJob, &check)
      @forwarding[identity] = true
      @status = "PENDING"
      assert_no_enqueued_jobs(only: TurnOffFeedbackForwardingJob, &check)
    end
  end

  test "both places show the same permissions, and only ones the app uses" do
    shown = ->(file) { Rails.root.join(file).read[/"Action": \[.*?\]/m].scan(/"(s[en]s:\w+)"/).flatten }
    docs = shown.call("docs/setup-ses.md")
    assert_includes docs, "ses:PutEmailIdentityFeedbackAttributes"
    assert_includes docs, "ses:GetConfigurationSetEventDestinations"
    assert_equal docs, shown.call("app/views/account/email_sending_setup/_step_credentials.html.erb")

    code = Dir[Rails.root.join("app/{jobs,models,services}/**/*.rb")].map { File.read(it) }.join
    # Sending an email can need this one too.
    unused = docs.without("ses:SendRawEmail").reject { code.match?(/\.#{it.split(":").last.underscore}\b/) }
    assert_empty unused
  end

  private

  def turn_off = TurnOffFeedbackForwardingJob.new(@team.reload).perform(@team)

  def logged
    log = StringIO.new
    before, Rails.logger = Rails.logger, ActiveSupport::Logger.new(log)
    yield
    log.string
  ensure
    Rails.logger = before
  end

  def destination(event, topic, *more) = {name: event, enabled: true, matching_event_types: [event, *more], sns_destination: {topic_arn: topic}}

  def subscription(**attributes)
    {protocol: "https", subscription_arn: "arn:aws:sns:us-east-1:123:t:1", endpoint: "https://mail.example.test/webhooks/ses/sns", **attributes}
  end

  # An Amazon that remembers. `errors` answers a request with an error.
  def aws(**errors)
    @turned_off = []
    @status = "SUCCESS"
    Aws.config[:sesv2] = {retry_limit: 0, stub_responses: {
      create_email_identity: "AlreadyExistsException",
      get_configuration_set_event_destinations: ->(context) {
        @asked_for << context.params[:configuration_set_name]
        {event_destinations: @destinations}
      },
      get_email_identity: ->(context) {
        identity = context.params[:email_identity]
        next "NotFoundException" unless @forwarding.key?(identity)
        {verification_status: @status, feedback_forwarding_status: @forwarding[identity]}
      },
      put_email_identity_feedback_attributes: ->(context) {
        assert_equal false, context.params[:email_forwarding_enabled]
        @turned_off << context.params[:email_identity]
        @forwarding[context.params[:email_identity]] = false
        {}
      }
    }.merge(errors)}
    Aws.config[:sns] = {stub_responses: {list_subscriptions_by_topic: ->(context) { {subscriptions: @subscriptions.fetch(context.params[:topic_arn])} }}}
  end
end
