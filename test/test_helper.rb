# Simplecov config has to come before literally everything else
# Open coverage/index.html in your browser after
# running your tests for test coverage results.
require "simplecov"
SimpleCov.command_name "test" + (ENV["TEST_ENV_NUMBER"] || "")
SimpleCov.start "rails" do
  # By default we don't include avo in coverage reports since it's not user-facing application code.
  # If you want to get test coverage for your avo resources, you can comment out or remove the next line.
  add_filter "/avo/"
end

ENV["RAILS_ENV"] ||= "test"
# Exempt factory-created users (all @example.com) from the SES paywall so
# controller tests can save AWS credentials without provisioning a Stripe
# subscription fixture. See Team#billing_exempt?.
ENV["BILLING_EXEMPT_EMAILS"] ||= "@example.com"
require_relative "../config/environment"
require "rails/test_help"

# Ses::ClientFor.account_id_for asks AWS whose keys these are.
Aws.config[:sts] = {stub_responses: true}

# Set the default language we test in to English.
I18n.default_locale = :en

# We've started loading seeds by default to try to reduce any duplication of effort trying to get the test
# environment to look the same as the actual development and production environments. This means a consolidation
# of setup for things like the plans available for subscriptions and which outgoing webhooks are available to users.
require File.expand_path("../../db/seeds", __FILE__)

if ENV["KNAPSACK_PRO_CI_NODE_INDEX"].present?
  require "knapsack_pro"
  knapsack_pro_adapter = KnapsackPro::Adapters::MinitestAdapter.bind
  knapsack_pro_adapter.set_test_helper_path(__FILE__)
else
  require "colorize"
  puts "Not requiring Knapsack Pro.".yellow
  puts "If you'd like to use Knapsack Pro make sure that you've set the environment variable KNAPSACK_PRO_CI_NODE_INDEX".yellow
end

require "sidekiq/testing"
Sidekiq::Testing.inline!

ENV["MINITEST_REPORTERS_REPORTS_DIR"] = "test/reports#{ENV["TEST_ENV_NUMBER"] || ""}"
require "minitest/reporters"

reporters = []

if ENV["BT_TEST_FORMAT"]&.downcase == "dots"
  # The classic "dot style" output:
  # ...S..E...F...
  reporters.push Minitest::Reporters::DefaultReporter.new
else
  # "Spec style" output that shows you which tests are executing as they run:
  # UserTest
  #   test_details_provided_should_be_true_when_details_are_provided  PASS (0.18s)
  reporters.push Minitest::Reporters::SpecReporter.new(print_failure_summary: true)
end

# This reporter generates XML documents into test/reports that are used by CI services to tally results.
# We add it last because doing so make the visible test output a little cleaner.
reporters.push Minitest::Reporters::JUnitReporter.new if ENV["CI"]

Minitest::Reporters.use! reporters

require "parallel_tests/test/runtime_logger" if ENV["PARALLEL_TESTS_RECORD_RUNTIME"]

begin
  require "bullet_train/billing/test_support"
  FactoryBot.definition_file_paths << BulletTrain::Billing::TestSupport::FACTORY_PATH
  FactoryBot.reload
rescue LoadError
end

begin
  require "bullet_train/billing/stripe/test_support"
  FactoryBot.definition_file_paths << BulletTrain::Billing::Stripe::TestSupport::FACTORY_PATH
  FactoryBot.reload
rescue LoadError
end

# Once a test forks, the debug gem makes Ruby wait at exit for any child
# process. The block email compiler is one that only ends when Ruby does, so the
# suite would never exit. In this mode debug leaves the parent alone.
DEBUGGER__::CONFIG[:fork_mode] = :parent if defined?(DEBUGGER__::CONFIG)

# Rendering an email downloads the stylesheets it links (see EmailInliner). In
# tests every download fails unless a test sets an answer.
module StylesheetDownloads
  class << self
    attr_accessor :answer
  end

  def get(url, ...)
    answer = StylesheetDownloads.answer or raise SocketError, "no network in tests: #{url}"
    answer.call(url)
  end
end
SsrfFilter.singleton_class.prepend(StylesheetDownloads)

# A timer left by one test would go off in a later one, and find that one's rows
# under the same ids: a rollback also takes back the numbers SQLite gave out.
module NoTimersLeft
  TIMERS = Concurrent::Array.new

  module Remember
    def execute(...) = super.tap { |timer| TIMERS << timer }
  end
  Concurrent::ScheduledTask.singleton_class.prepend(Remember)

  def self.stop = TIMERS.shift(TIMERS.size).each(&:cancel)

  def after_teardown
    super
  ensure
    NoTimersLeft.stop
  end
end

ActiveSupport::TestCase.class_eval do
  include NoTimersLeft

  # Run tests in parallel with specified workers
  # parallelize(workers: :number_of_processors)

  fixtures :all

  # Add more helper methods to be used by all tests here...
end

# Also blocks calls to the real Stripe, in every test.
require_relative "support/fake_stripe"

class ActiveSupport::TestCase
  include FactoryBot::Syntax::Methods

  # A test that calls a controller directly skips the middleware that clears
  # this, and the next test's changes would be credited to its user.
  setup { RequestStore.clear! }

  # What a marketing email needs before SesSender will send it (see
  # CampaignSendCheck): for markdown or plain-text bodies, and for MJML.
  EMAIL_FOOTER = "\n\nUnsubscribe: {{unsubscribe_url}}\n123 Main St, Austin, TX 78701"
  EMAIL_FOOTER_MJML = '<br/><a href="{{unsubscribe_url}}">Unsubscribe</a><br/>123 Main St, Austin, TX 78701'

  # What the AWS client raises when SES refuses this one email.
  def ses_refusal(message = "Message rejected")
    context = Seahorse::Client::RequestContext.new
    context.http_response.status_code = 400
    Aws::SESV2::Errors::MessageRejected.new(context, message)
  end

  # Runs the block as production would, where nothing may pretend to send.
  def in_production
    original = Rails.env
    Rails.env = "production"
    yield
  ensure
    Rails.env = original
  end

  # Writes `email` to a subscriber the way rows from before emails were
  # lowercased are stored: with the capitals (or spaces) it was typed with.
  # `Subscriber#email=` normalizes now, so the encrypted value goes straight
  # to the column.
  def store_legacy_email(subscriber, email)
    type = Subscriber.type_for_attribute("email").cast_type
    Subscriber.connection.update(
      Subscriber.sanitize_sql(["UPDATE subscribers SET email = ?, email_domain = ? WHERE id = ?",
        type.serialize(email), email.split("@", 2)[1].strip.downcase, subscriber.id])
    )
    subscriber.reload
  end

  def create_legacy_subscriber(team, email, **attributes)
    subscriber = team.subscribers.create!(email: "placeholder-#{SecureRandom.hex(4)}@legacy.test", **attributes)
    store_legacy_email(subscriber, email)
  end
end
