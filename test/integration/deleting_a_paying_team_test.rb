require "test_helper"

# Every page and endpoint that can delete a team, or looks like it could.
class DeletingAPayingTeamTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  MESSAGE = I18n.t("activerecord.errors.models.team.attributes.base.subscription_not_cancelled")
  IN_PROGRESS = I18n.t("account.teams.deletion.in_progress")
  FAILED = I18n.t("account.teams.deletion.failed")

  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    @other_team = create(:team)
    create(:membership, team: @other_team, user: @user, role_ids: [Role.admin.id])
    @row = create(:billing_stripe_subscription, team: @team, stripe_subscription_id: "sub_1")
    @subscription = create(:billing_subscription, team: @team, provider_subscription: @row, status: "active")
    @subscription.included_prices.create!(price_id: Billing::HostedPrice.current.id, quantity: 1)
    sign_in @user
    # Production runs jobs after the request; the test default runs them in it.
    @queue_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
  end

  teardown { ActiveJob::Base.queue_adapter = @queue_adapter }

  test "the settings page says it's in progress, then the team and its subscription are gone" do
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_1")
      delete account_team_url(@team)
      assert_redirected_to account_teams_url
      assert_equal IN_PROGRESS, flash[:notice]
      assert_empty stripe.requests

      get account_teams_url
      assert_select "[role=status][data-controller=reload]", text: /#{Regexp.escape(IN_PROGRESS)}/o

      perform_enqueued_jobs
      assert_equal ["sub_1"], stripe.cancelled
      assert_not Team.exists?(@team.id)

      get account_teams_url
      assert_redirected_to account_team_url(@other_team)
    end
  end

  test "a failure is shown on the team list and the team's page, and trying again works" do
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_1")
      stripe.fail_with(500, type: "api_error", message: "down")
      delete account_team_url(@team)
      perform_enqueued_jobs
      assert Team.exists?(@team.id)

      [account_teams_url, account_team_url(@team)].each do |page|
        get page
        assert_select "[role=alert]", text: /#{Regexp.escape(MESSAGE)}/o
      end

      stripe.failure = nil
      delete account_team_url(@team)
      get account_teams_url
      assert_select "[role=alert]", count: 0
      perform_enqueued_jobs
      assert_not Team.exists?(@team.id)
    end
  end

  test "a slow Stripe doesn't slow the page down, and the delete still finishes" do
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_1")
      stripe.slow = {only: //, seconds: 0.5}
      delete account_team_url(@team)
      assert_empty stripe.requests

      perform_enqueued_jobs
      assert_not Team.exists?(@team.id)
      assert_operator stripe.requests.size, :>=, 2
    end
  end

  test "a Stripe that's too slow to answer is shown as a failure, and nothing is deleted" do
    read_timeout = Stripe.read_timeout
    FakeStripe.run do |stripe|
      Stripe.read_timeout = 0.2
      stripe.add_subscription("sub_1")
      stripe.slow = {only: //, seconds: 1}
      delete account_team_url(@team)
      perform_enqueued_jobs

      assert_equal MESSAGE, @team.reload.deletion_failure
      assert Billing::Stripe::Subscription.exists?(@row.id)
    end
  ensure
    Stripe.read_timeout = read_timeout
  end

  test "a delete that fails after the cancel says so and keeps the team" do
    blocker = ->(team) { throw :abort }
    Team.set_callback(:destroy, :before, blocker)
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_1")
      delete account_team_url(@team)
      perform_enqueued_jobs
      assert_equal FAILED, @team.reload.deletion_failure
      assert_equal "canceled", @subscription.reload.status
    end
  ensure
    Team.skip_callback(:destroy, :before, blocker)
  end

  test "an error in the job is shown and still reported" do
    crash = ->(team) { raise "disk full" }
    Team.set_callback(:destroy, :before, crash)
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_1")
      @team.delete_later
      assert_raises(RuntimeError) { DeleteTeamJob.perform_now(@team.id) }
      assert_equal FAILED, @team.reload.deletion_failure
    end
  ensure
    Team.skip_callback(:destroy, :before, crash)
  end

  test "a job that never ran is shown as a failure, and does nothing if it runs later" do
    FakeStripe.run do |stripe|
      delete account_team_url(@team)
      travel 16.minutes do
        assert_equal FAILED, @team.reload.deletion_failure
        perform_enqueued_jobs
        assert Team.exists?(@team.id)
        assert_empty stripe.requests
      end
      travel(25.hours) { assert_nil @team.reload.deletion_failure }
    end
  end

  test "two clicks start one job" do
    assert_enqueued_jobs 1, only: DeleteTeamJob do
      2.times { delete account_team_url(@team) }
    end
  end

  test "JSON says the delete was accepted" do
    delete account_team_url(@team, format: :json)
    assert_response :accepted
    assert_equal IN_PROGRESS, response.parsed_body["message"]
  end

  test "a team that's being deleted doesn't count as another team" do
    delete account_team_url(@team)
    assert_no_difference("Team.count") { delete account_team_url(@other_team) }
    assert_equal I18n.t("account.teams.notifications.cannot_delete_last_team"), flash[:alert]
  end

  test "a team without billing is deleted at once" do
    assert_no_enqueued_jobs(only: DeleteTeamJob) { delete account_team_url(@other_team) }
    assert_not Team.exists?(@other_team.id)
  end

  test "the admin panel follows the same rule" do
    before, ENV["DEVELOPER_EMAILS"] = ENV["DEVELOPER_EMAILS"], @user.email
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_1")
      stripe.fail_with(500, type: "api_error", message: "down")
      delete "/admin/avo/resources/teams/#{@team.id}"
      assert_equal IN_PROGRESS, flash[:notice]
      assert_empty stripe.requests
      perform_enqueued_jobs
      get "/admin/avo/resources/teams/#{@team.id}"
      assert_includes CGI.unescapeHTML(response.body), MESSAGE

      stripe.failure = nil
      delete "/admin/avo/resources/teams/#{@team.id}"
      perform_enqueued_jobs
      assert_equal ["sub_1"], stripe.cancelled
      assert_not Team.exists?(@team.id)

      delete "/admin/avo/resources/teams/#{create(:team).id}"
      assert_not_equal IN_PROGRESS, flash[:notice]
    end
  ensure
    ENV["DEVELOPER_EMAILS"] = before
  end

  test "deleting the last member's account doesn't delete the team or its billing rows" do
    delete "/users"
    assert_not User.exists?(@user.id)
    assert Team.exists?(@team.id)
    assert Billing::Stripe::Subscription.exists?(@row.id)
  end

  test "a checkout is saved when it's opened and closed when the team is deleted" do
    open_checkouts do |stripe|
      post checkout_account_billing_stripe_subscription_path(@row)
      assert_redirected_to "https://checkout.example.test/cs_1"
      assert_equal ["cs_1"], @row.reload.checkout_session_ids

      # A new Stripe idempotency key opens a second one. The first can still be paid.
      travel(1.minute) { @row.touch }
      post checkout_account_billing_stripe_subscription_path(@row)
      assert_equal %w[cs_1 cs_2], @row.reload.checkout_session_ids

      @team.destroy
      assert_equal %w[expired expired], stripe.sessions.values.pluck(:status)
      assert_not Team.exists?(@team.id)
    end
  end

  test "opening the same checkout twice doesn't open a second one" do
    open_checkouts do |stripe|
      @row.update_columns(updated_at: 1.hour.ago)
      2.times { post checkout_account_billing_stripe_subscription_path(@row) }
      assert_equal ["cs_1"], stripe.sessions.keys
      assert_equal ["cs_1"], @row.reload.checkout_session_ids
    end
  end

  test "sends Stripe the same checkout as the gem" do
    [nil, "cus_1"].each do |customer|
      @team.update!(stripe_customer_id: customer)
      ours, gems = open_checkouts do |stripe|
        post checkout_account_billing_stripe_subscription_path(@row)
        with_the_gems_checkout { post checkout_account_billing_stripe_subscription_path(@row) }
        stripe.requests.map { |request| request.slice(:params, :idempotency_key) }
      end
      assert_equal gems, ours
      assert_equal customer.to_s, ours[:params]["customer"].to_s
    end
  end

  test "a checkout can be opened again after a delete that failed" do
    open_checkouts do |stripe|
      @row.update_columns(updated_at: 1.hour.ago)
      post checkout_account_billing_stripe_subscription_path(@row)
      @team.update!(stripe_customer_id: "cus_1")
      stripe.fail_with(500, type: "api_error", message: "down", only: %r{DELETE})
      stripe.add_subscription("sub_other", customer: "cus_1")
      assert_not @team.destroy
      assert_equal "expired", stripe.sessions["cs_1"][:status]

      post checkout_account_billing_stripe_subscription_path(@row)
      assert_redirected_to "https://checkout.example.test/cs_2"
    end
  end

  test "the delete button says the subscription ends without a refund" do
    get edit_account_team_url(@team)
    assert_select "a[data-turbo-method=delete][data-turbo-confirm*=?]", "without a refund"
  end

  test "no checkout can be opened while the team is being deleted" do
    open_checkouts do |stripe|
      @team.delete_later
      post checkout_account_billing_stripe_subscription_path(@row)
      assert_redirected_to account_teams_path
      assert_empty stripe.requests
    end
  end

  test "late Stripe events for a deleted team are ignored once nothing is running" do
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_ended", status: "canceled")
      late_events("sub_ended").each { |event| assert_nothing_raised { event.process } }
      late_events("sub_missing").each { |event| assert_nothing_raised { event.process } }
      webhook("checkout.session.completed", client_reference_id: "0", subscription: nil).process
    end
  end

  test "Stripe events for a running subscription we have no record of are reported by name" do
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_running")
      checks = Billing::ChecksUnknownSubscriptions
      late_events("sub_running").zip([checks::PaidForDeletedRecord] + [checks::UnknownSubscription] * 3) do |event, error_class|
        error = assert_raises(error_class) { event.process }
        assert_match(/sub_running is active, but there's no record of it here/, error.message)
      end

      stripe.fail_with(500, type: "api_error", message: "down")
      late_events("sub_running").each { |event| assert_raises(Stripe::APIError) { event.process } }
    end
  end

  test "Stripe's news about a cancelled subscription we still have is saved" do
    webhook("customer.subscription.deleted", id: "sub_1", status: "canceled").process
    assert_equal "canceled", @subscription.reload.status
  end

  private

  def open_checkouts
    controller = Account::Billing::Stripe::SubscriptionsController
    # Ability only grants billing access when a Stripe key is set at boot.
    controller.define_method(:current_ability) { Object.new.extend(CanCan::Ability).tap { |ability| ability.can :manage, :all } }
    @row.update!(stripe_subscription_id: nil)
    @subscription.update!(status: "initiated")
    FakeStripe.run { |stripe| yield stripe }
  ensure
    controller.remove_method(:current_ability)
  end

  # The events' own status is old: Stripe is asked for the current one.
  def late_events(id)
    [
      webhook("checkout.session.completed", id: "cs_1", client_reference_id: "0", subscription: id),
      webhook("customer.subscription.created", id:, status: "active"),
      webhook("customer.subscription.updated", id:, status: "active"),
      webhook("customer.subscription.deleted", id:, status: "canceled")
    ]
  end

  def with_the_gems_checkout
    ours = Billing::SavesCheckoutSession.instance_method(:checkout)
    Billing::SavesCheckoutSession.remove_method(:checkout)
    yield
  ensure
    Billing::SavesCheckoutSession.define_method(:checkout, ours)
  end

  def webhook(type, **object)
    Webhooks::Incoming::StripeWebhook.new(data: {type:, data: {object:}})
  end
end
