require "test_helper"

# Every page and endpoint that can delete a team, or looks like it could.
class DeletingAPayingTeamTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  MESSAGE = I18n.t("activerecord.errors.models.team.attributes.base.subscription_not_cancelled")

  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    create(:membership, team: create(:team), user: @user, role_ids: [Role.admin.id])
    @row = create(:billing_stripe_subscription, team: @team, stripe_subscription_id: "sub_1")
    @subscription = create(:billing_subscription, team: @team, provider_subscription: @row, status: "active")
    @subscription.included_prices.create!(price_id: Billing::HostedPrice.current.id, quantity: 1)
    sign_in @user
  end

  test "the settings page cancels the subscription, then deletes the team" do
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_1")
      delete account_team_url(@team)

      assert_redirected_to account_teams_url
      assert_equal ["sub_1"], stripe.cancelled
      assert_not Team.exists?(@team.id)
    end
  end

  test "the settings page says so when the subscription can't be cancelled" do
    FakeStripe.run do |stripe|
      stripe.fail_with(500, type: "api_error", message: "down")
      delete account_team_url(@team)
      assert_redirected_to edit_account_team_url(@team)
      assert_equal MESSAGE, flash[:alert]

      delete account_team_url(@team, format: :json)
      assert_response :unprocessable_entity
      assert_equal [MESSAGE], response.parsed_body["base"]
      assert Team.exists?(@team.id)
    end
  end

  test "the admin panel follows the same rule" do
    before, ENV["DEVELOPER_EMAILS"] = ENV["DEVELOPER_EMAILS"], @user.email
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_1")
      stripe.fail_with(500, type: "api_error", message: "down")
      delete "/admin/avo/resources/teams/#{@team.id}", as: :turbo_stream
      assert_includes flash[:error], MESSAGE
      assert Team.exists?(@team.id)

      stripe.failure = nil
      delete "/admin/avo/resources/teams/#{@team.id}", as: :turbo_stream
      assert_equal ["sub_1"], stripe.cancelled
      assert_not Team.exists?(@team.id)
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

  test "a checkout opened from the billing page is closed when the team is deleted" do
    controller = Account::Billing::Stripe::SubscriptionsController
    # Ability only grants billing access when a Stripe key is set at boot.
    controller.define_method(:current_ability) { Object.new.extend(CanCan::Ability).tap { |ability| ability.can :manage, :all } }
    @row.update!(stripe_subscription_id: nil)
    @subscription.update!(status: "initiated")

    FakeStripe.run do |stripe|
      post checkout_account_billing_stripe_subscription_path(@row)
      assert_equal ["open"], stripe.sessions.values.pluck(:status)

      delete account_team_url(@team)
      assert_equal ["expired"], stripe.sessions.values.pluck(:status)
      assert_not Team.exists?(@team.id)
    end
  ensure
    controller.remove_method(:current_ability)
  end

  test "Stripe's news about a deleted team's cancelled subscription is ignored" do
    assert_nothing_raised { webhook("customer.subscription.deleted", id: "sub_gone", status: "canceled").process }
    assert_raises(NoMethodError) { webhook("customer.subscription.updated", id: "sub_gone", status: "active").process }
  end

  test "Stripe's news about a cancelled subscription we still have is saved" do
    webhook("customer.subscription.deleted", id: "sub_1", status: "canceled").process
    assert_equal "canceled", @subscription.reload.status
  end

  private

  def webhook(type, **object)
    Webhooks::Incoming::StripeWebhook.new(data: {type:, data: {object:}})
  end
end
