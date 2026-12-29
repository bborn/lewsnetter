require "test_helper"

# Every way an admin can stop being one, on a team that has a connected app.
# The app is an admin too, so only the billing rule applies.
class KeepingAnAdminOnAPayingTeamTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  NOT_CHECKED = I18n.t("activerecord.errors.models.membership.attributes.base.billing_not_checked")

  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    @membership = @team.memberships.find_by!(user: @user)
    @row = create(:billing_stripe_subscription, team: @team, stripe_subscription_id: "sub_1")
    create(:billing_subscription, team: @team, provider_subscription: @row, status: "active")
      .included_prices.create!(price_id: Billing::HostedPrice.current.id, quantity: 1)
    @connected = create(:platform_application, team: @team)
    sign_in @user
  end

  teardown { Stripe::Instrumentation.unsubscribe(:request_begin, :while_asking) }

  WAYS = {
    "leaving" => ->(test) { test.delete test.account_membership_path(test.membership) },
    "being demoted" => ->(test) { test.post test.demote_account_membership_path(test.membership) },
    "unchecking the role" => ->(test) { test.patch test.account_membership_path(test.membership), params: {membership: {role_ids: [""]}} }
  }
  attr_reader :membership

  WAYS.each do |name, act|
    test "#{name} is refused for the only person who is an admin" do
      with_subscription do |stripe|
        instance_exec(self, &act)
        assert_redirected_to account_team_memberships_path(@team)
        assert_equal refusal, flash[:alert]
        assert_nil flash[:notice]
        assert_still_admin
        assert_empty stripe.paths.grep_v(/\AGET/)
      end
    end

    test "#{name} works when someone else is an admin too" do
      add_admin
      with_subscription do |stripe|
        instance_exec(self, &act)
        assert_nil flash[:alert]
        assert_not_admin
        assert_empty stripe.requests
      end
    end

    test "#{name} works once the subscription has ended, and closes an open checkout" do
      @row.remember_checkout_session("cs_1")
      with_subscription(status: "canceled") do |stripe|
        stripe.add_session("cs_1", client_reference_id: @row.id)
        instance_exec(self, &act)
        assert_nil flash[:alert]
        assert_not_admin
        assert_equal "expired", stripe.sessions["cs_1"][:status]
      end
    end

    test "#{name} works like before on a team without billing" do
      remove_billing
      FakeStripe.run do |stripe|
        instance_exec(self, &act)
        assert_not_admin
        assert_empty stripe.requests
      end
    end

    test "#{name} is refused when Stripe can't answer" do
      with_subscription do |stripe|
        stripe.fail_with(500, type: "api_error", message: "down")
        instance_exec(self, &act)
        assert_equal NOT_CHECKED, flash[:alert]
        assert_still_admin
      end
    end

    test "#{name} is refused when the other admin leaves at the same moment" do
      other = add_admin
      with_subscription do
        leaves_after_the_first_look(other) { instance_exec(self, &act) }
        assert_equal NOT_CHECKED, flash[:alert]
        assert_still_admin
      end
    end
  end

  test "Bullet Train's own rule still comes first, without asking Stripe" do
    @connected.destroy!
    with_subscription do |stripe|
      WAYS.each_value do |act|
        instance_exec(self, &act)
        assert_match(/Sorry, you can't (demote|remove) the last admin/, flash[:alert])
        assert_still_admin
      end
      assert_empty stripe.requests
    end
  end

  test "someone who was only invited doesn't count" do
    @connected.destroy!
    invited = Membership.create!(team: @team, user_email: "invited@example.com", role_ids: [Role.admin.id])
    Invitation.create!(team: @team, email: "invited@example.com", from_membership: @membership, uuid: SecureRandom.hex, membership: invited)
    with_subscription do
      post demote_account_membership_path(@membership)
      assert_equal refusal, flash[:alert]
      assert_still_admin
    end
  end

  test "moving to another team is allowed when someone else is an admin, or without billing" do
    elsewhere = create(:team)
    with_subscription do |stripe|
      other = add_admin
      assert other.update!(team: elsewhere)
      remove_billing
      assert @membership.update(team: elsewhere)
      assert_empty stripe.requests
    end
  end

  test "every way of saving asks before the change" do
    with_subscription do
      [
        -> { @membership.update(role_ids: []) }, -> { @membership.update!(user: nil) }, -> { @membership.update_attribute(:team, create(:team)) }
      ].each do |change|
        assert_equal refusal, assert_raises(Memberships::KeepsBillingAdmin::Refused) { change.call }.message
        assert_still_admin
        # Where Stripe can't be asked.
        assert_equal NOT_CHECKED, assert_raises(Memberships::KeepsBillingAdmin::Refused) { Membership.transaction { change.call } }.message
        assert_still_admin
      end
    end
  end

  test "an earlier check doesn't count for a later change" do
    with_subscription(status: "canceled") do |stripe|
      assert @membership.update(role_ids: [])
      assert @membership.update(role_ids: [Role.admin.id])
      stripe.subscriptions["sub_1"][:status] = "active"
      leaves_after_the_first_look(add_admin) do
        assert_raises(Memberships::KeepsBillingAdmin::Refused) { @membership.update(role_ids: []) }
      end
      assert_still_admin
    end
  end

  test "members and apps can be removed" do
    member = create(:membership, team: @team, user: create(:onboarded_user), user_email: "member@example.com")
    with_subscription do |stripe|
      delete account_membership_path(member)
      assert_nil member.reload.user
      @connected.destroy!
      assert_empty stripe.requests
    end
  end

  test "a membership can still be edited" do
    with_subscription do |stripe|
      patch account_membership_path(@membership), params: {membership: {user_first_name: "New", role_ids: [Role.admin.id]}}
      assert_equal "New", @membership.reload.user_first_name
      assert_empty stripe.requests
    end
  end

  test "JSON says why" do
    with_subscription do
      patch account_membership_path(@membership), params: {membership: {role_ids: [""]}}, as: :json
      assert_response :unprocessable_entity
      assert_equal({"base" => [refusal]}, response.parsed_body)
      assert_still_admin
    end
  end

  test "the API follows the same rule" do
    with_subscription do |stripe|
      delete_by_api
      assert_response :unprocessable_entity
      assert_equal({"base" => [refusal]}, response.parsed_body)
      assert_still_admin

      stripe.subscriptions["sub_1"][:status] = "canceled"
      delete_by_api
      assert_response :no_content
      assert_not Membership.exists?(@membership.id)
    end
  end

  test "the API still deletes the last admin of a team without billing" do
    remove_billing
    FakeStripe.run do |stripe|
      delete_by_api
      assert_response :no_content
      assert_not Membership.exists?(@membership.id)
      assert_empty stripe.requests
    end
  end

  {
    "opened" => ->(row) { row.remember_checkout_session("cs_2") },
    "paid" => ->(row) { row.update!(stripe_subscription_id: "sub_2") }
  }.each do |what, happens|
    test "deleting is refused when a checkout is #{what} while Stripe is answering" do
      @row.remember_checkout_session("cs_1")
      with_subscription(status: "canceled") do |stripe|
        stripe.add_session("cs_1", client_reference_id: @row.id)
        Stripe::Instrumentation.subscribe(:request_begin, :while_asking) do |event|
          happens.call(Billing::Stripe::Subscription.find(@row.id)) if event.method == :post
        end
        assert_not @membership.destroy
        assert_equal [NOT_CHECKED], @membership.errors.full_messages
        assert_still_admin
      end
    end
  end

  test "deleting the team doesn't ask about each admin" do
    @team.update!(stripe_customer_id: "cus_1")
    with_subscription do |stripe|
      assert @team.destroy
      assert_equal ["sub_1"], stripe.cancelled
    end
  end

  test "the admin panel follows the same rule" do
    before, ENV["DEVELOPER_EMAILS"] = ENV["DEVELOPER_EMAILS"], @user.email
    with_subscription do
      elsewhere = create(:team)
      [{role_ids: "[]"}, {user_id: ""}, {team_id: elsewhere.to_param}].each do |change|
        patch "/admin/avo/resources/memberships/#{@membership.id}", params: {membership: change}
        assert_response :unprocessable_entity
        assert_includes CGI.unescapeHTML(response.body), refusal
        assert_still_admin
      end

      delete "/admin/avo/resources/memberships/#{@membership.id}"
      assert_match(/is the only admin of/, response.body + flash[:error].to_s)
      assert_still_admin
    end
  ensure
    ENV["DEVELOPER_EMAILS"] = before
  end

  private

  def refusal
    "#{@membership.name} is the only admin of #{@team.name}, which has a subscription. " \
      "Make someone else an admin first. Connected apps don't count."
  end

  def with_subscription(**attributes)
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_1", **attributes)
      yield stripe
    end
  end

  def add_admin
    create(:membership, team: @team, user: create(:onboarded_user), user_email: "other@example.com", role_ids: [Role.admin.id])
  end

  # Before the change is saved.
  def leaves_after_the_first_look(other)
    admins = Team.instance_method(:billing_admins)
    Team.define_method(:billing_admins) do
      admins.bind_call(self).tap { Membership.where(id: other.id).update_all(user_id: nil) }
    end
    yield
  ensure
    Team.define_method(:billing_admins, admins)
  end

  def remove_billing
    Billing::Subscriptions::IncludedPrice.delete_all
    Billing::Subscription.delete_all
    Billing::Stripe::Subscription.delete_all
  end

  def delete_by_api
    token = Doorkeeper::AccessToken.create!(resource_owner_id: @user.id, application: @connected, scopes: "read write delete", token: SecureRandom.hex)
    delete "/api/v1/memberships/#{@membership.id}", headers: {"Authorization" => "Bearer #{token.token}"}
  end

  def assert_still_admin
    @membership.reload
    assert_equal [@team, @user], [@membership.team, @membership.user]
    assert @membership.admin?
  end

  def assert_not_admin
    @membership.reload
    assert @membership.user.nil? || !@membership.admin?
  end
end
