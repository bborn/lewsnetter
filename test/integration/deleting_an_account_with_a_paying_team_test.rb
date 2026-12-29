require "test_helper"

# Every way of deleting an account, when a team it leaves behind has Stripe billing.
class DeletingAnAccountWithAPayingTeamTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  NOT_CHECKED = I18n.t("activerecord.errors.models.user.attributes.base.billing_not_checked")

  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    @row = create(:billing_stripe_subscription, team: @team, stripe_subscription_id: "sub_1")
    create(:billing_subscription, team: @team, provider_subscription: @row, status: "active")
      .included_prices.create!(price_id: Billing::HostedPrice.current.id, quantity: 1)
    sign_in @user
  end

  teardown { Stripe::Instrumentation.unsubscribe(:request_begin, :while_asking) }

  test "the only admin of a paying team is told to delete the team first, and stays signed in" do
    add_team
    with_subscription do |stripe|
      delete "/users"
      assert_redirected_to account_teams_path
      assert_equal "You're the only admin of #{@team.name}, which has a subscription. " \
        "Delete that team first, which ends the subscription, and then your account.", flash[:alert]
      assert_nothing_deleted
      assert_only_read stripe

      get account_teams_path
      assert_response :success
    end
  end

  test "with others in the team, they can also make one of them an admin, and that works" do
    robot = create(:membership, team: @team, user: create(:user), user_email: "robot@example.com", platform_agent: true)
    invited = @team.memberships.create!(user_email: "invited@example.com")
    @team.invitations.create!(email: "invited@example.com", from_membership: @user.memberships.first, membership: invited)
    with_subscription do |stripe|
      delete "/users"
      assert_match(/Delete that team first/, flash[:alert], "a robot or an open invitation can't take over")

      mate = create(:membership, team: @team, user: create(:onboarded_user), user_email: "mate@example.com", role_ids: ["editor"])
      delete "/users"
      assert_equal "You're the only admin of #{@team.name}, which has a subscription. Make someone else an admin, " \
        "or delete that team, which ends the subscription. Then you can delete your account.", flash[:alert]
      assert_nothing_deleted

      mate.update!(role_ids: ["admin"])
      delete "/users"
      assert_not User.exists?(@user.id)
      assert Team.exists?(@team.id)
      assert_only_read stripe
      assert Membership.exists?(robot.id)
    end
  end

  test "JSON gets the reason, not a page" do
    with_subscription do
      ["/users.json", "/users"].each do |path|
        delete path, as: :json
        assert_response :unprocessable_entity
        assert_match(/only admin of #{@team.name}/, response.parsed_body["base"].sole)
      end
      assert_nothing_deleted
    end
  end

  test "following the advice works" do
    add_team
    with_subscription do |stripe|
      delete account_team_path(@team)
      assert_not Team.exists?(@team.id)
      assert_equal ["sub_1"], stripe.cancelled

      delete "/users"
      assert_not User.exists?(@user.id)
    end
  end

  test "following the advice works for someone with only one team" do
    with_subscription do |stripe|
      delete "/users"
      assert_match(/Delete that team first/, flash[:alert])

      delete account_team_path(@team, only_team: true)
      assert_not Team.exists?(@team.id)
      assert_equal ["sub_1"], stripe.cancelled

      delete "/users"
      assert_not User.exists?(@user.id)
    end
  end

  %w[trialing past_due unpaid incomplete paused].each do |status|
    test "a subscription that is #{status} counts" do
      with_subscription(status:) { assert_refused }
    end
  end

  test "a subscription set to cancel at period end counts" do
    with_subscription(cancel_at_period_end: true) { assert_refused }
  end

  test "asks Stripe even when our row says canceled" do
    Billing::Subscription.update_all(status: "canceled")
    with_subscription { assert_refused }
  end

  test "a subscription we have no row for counts" do
    Billing::Subscription.destroy_all
    @team.update!(stripe_customer_id: "cus_1")
    with_subscription { assert_refused }
  end

  test "a checkout that was paid before we heard about it counts" do
    initiated_checkout("cs_1")
    with_subscription do |stripe|
      stripe.add_session("cs_1", client_reference_id: @row.id, status: "complete", subscription: "sub_1")
      assert_refused
    end
  end

  test "an open checkout is closed first" do
    initiated_checkout("cs_1")
    FakeStripe.run do |stripe|
      stripe.add_session("cs_1", client_reference_id: @row.id)
      assert @user.destroy
      assert_equal "expired", stripe.sessions["cs_1"][:status]
      assert Team.exists?(@team.id)
    end
  end

  %w[canceled incomplete_expired].each do |status|
    test "a subscription that is #{status} doesn't count" do
      with_subscription(status:) do
        delete "/users"
        assert_redirected_to "/"
        assert_not User.exists?(@user.id)
        assert Team.exists?(@team.id)
      end
    end
  end

  test "deletes nothing when Stripe says no" do
    with_subscription do |stripe|
      stripe.fail_with(500, type: "api_error", message: "Stripe is down")
      errors = capture_sentry { delete "/users" }
      assert_equal NOT_CHECKED, flash[:alert]
      assert_nothing_deleted
      assert_equal [Stripe::APIError], errors.map(&:class)
    end
  end

  test "a slow Stripe is given up on in time to answer the person" do
    limit = Billing::CancelTeamSubscriptions::WEB_TIME_LIMIT + 2 * Stripe.read_timeout
    assert_operator limit, :<, 30

    with_subscription do |stripe|
      @team.update!(stripe_customer_id: "cus_1")
      stripe.slow = {only: //, seconds: 0.2}
      stub_const(Billing::CancelTeamSubscriptions, :WEB_TIME_LIMIT, 0.1.seconds) { assert_not @user.destroy }
      assert_equal [NOT_CHECKED], @user.errors.full_messages
      assert_equal 1, stripe.requests.size
      assert_nothing_deleted
    end
  end

  test "all of someone's teams share the time limit" do
    second = add_team
    create(:billing_stripe_subscription, team: second, stripe_subscription_id: "sub_2")
    with_subscription(status: "canceled") do |stripe|
      stripe.slow = {only: //, seconds: 0.2}
      stub_const(Billing::CancelTeamSubscriptions, :WEB_TIME_LIMIT, 0.1.seconds) { assert_not @user.destroy }
      assert_equal 1, stripe.requests.size
    end
  end

  test "every team is checked, not just the first" do
    second = add_team
    create(:billing_stripe_subscription, team: second, stripe_subscription_id: "sub_2")
    with_subscription(status: "canceled") do |stripe|
      stripe.add_subscription("sub_2")
      assert_not @user.destroy
      assert_match second.name, @user.errors.full_messages.sole
    end
  end

  test "an admin can leave when another admin stays" do
    create(:membership, team: @team, user: create(:onboarded_user), role_ids: [Role.admin.id])
    with_subscription do |stripe|
      assert @user.destroy
      assert_empty stripe.requests
    end
  end

  test "bots, members and people who were only invited can't take over" do
    create(:platform_application, team: @team)
    create(:membership, team: @team, user: create(:onboarded_user))
    create(:membership, team: @team, user: nil, user_email: "invited@example.com", role_ids: [Role.admin.id])
    with_subscription { assert_refused }
  end

  test "someone who isn't an admin can leave" do
    member = create(:onboarded_user)
    create(:membership, team: @team, user: member)
    with_subscription do |stripe|
      assert member.destroy
      assert_empty stripe.requests
    end
  end

  test "someone who isn't an admin can leave a team that has none" do
    team = create(:team)
    create(:billing_stripe_subscription, team:, stripe_subscription_id: "sub_1")
    member = create(:onboarded_user)
    create(:membership, team:, user: member)
    with_subscription do |stripe|
      assert member.destroy
      assert_empty stripe.requests
    end
  end

  test "a bot is removed with its app" do
    app = create(:platform_application, team: @team)
    bot = app.user
    with_subscription do |stripe|
      app.destroy!
      assert_not User.exists?(bot.id)
      assert_empty stripe.requests
    end
  end

  test "deletes nothing when the other admin leaves while Stripe is answering" do
    other = create(:onboarded_user)
    create(:membership, team: add_team, user: other, user_email: other.email, role_ids: [Role.admin.id])
    with_subscription(status: "canceled") do
      Stripe::Instrumentation.subscribe(:request_begin, :while_asking) { Membership.where(user_id: other.id).delete_all }
      assert_not @user.destroy
      assert_equal [NOT_CHECKED], @user.errors.full_messages
      assert_nothing_deleted
    end
  end

  test "deletes nothing when a checkout is opened in another tab while Stripe is answering" do
    initiated_checkout("cs_1")
    FakeStripe.run do |stripe|
      %w[cs_1 cs_2].each { |id| stripe.add_session(id, client_reference_id: @row.id) }
      Stripe::Instrumentation.subscribe(:request_begin, :while_asking) do |event|
        Billing::Stripe::Subscription.find(@row.id).remember_checkout_session("cs_2") if event.method == :post
      end
      assert_not @user.destroy
      assert_equal [NOT_CHECKED], @user.errors.full_messages
      assert_nothing_deleted

      # The second try closes that one too.
      assert User.find(@user.id).destroy
      assert_equal %w[expired expired], stripe.sessions.values.pluck(:status)
    end
  end

  test "someone who invited others can delete their account, and another admin takes over the invitation" do
    owner, inviter, invitation = invite
    assert inviter.user.destroy
    assert_equal owner.memberships.sole, invitation.reload.from_membership
    assert_nil invitation.membership.added_by
    assert_invitation_works(invitation, from: owner.name)
  end

  test "without another admin the invitation is from the team" do
    owner, inviter, invitation = invite
    create(:platform_application, team: invitation.team)
    owner.memberships.sole.update_columns(role_ids: [])
    assert inviter.user.destroy
    assert_nil invitation.reload.inviter
    assert_not Invitation.new(team: invitation.team, email: "other@example.com", uuid: SecureRandom.hex).valid?

    before, ENV["DEVELOPER_EMAILS"] = ENV["DEVELOPER_EMAILS"], owner.email
    sign_in owner
    ["", "/#{invitation.id}", "/#{invitation.id}/edit"].each do |path|
      get "/admin/avo/resources/invitations#{path}"
      assert_response :success
    end
    assert_invitation_works(invitation, from: invitation.team.name)
  ensure
    ENV["DEVELOPER_EMAILS"] = before
  end

  test "an account without billing is deleted without calling Stripe" do
    user = create(:onboarded_user)
    FakeStripe.run do |stripe|
      assert user.destroy
      assert_empty stripe.requests
    end
  end

  test "the admin panel says why" do
    operator = create(:onboarded_user)
    original = ENV["DEVELOPER_EMAILS"]
    ENV["DEVELOPER_EMAILS"] = operator.email
    sign_in operator
    with_subscription do
      delete "/admin/avo/resources/users/#{@user.id}"
      assert_match(/only admin of #{@team.name}/, response.body + flash[:error].to_s)
      assert_nothing_deleted
    end
  ensure
    ENV["DEVELOPER_EMAILS"] = original
  end

  private

  def invite
    owner = create(:onboarded_user)
    team = owner.current_team
    team.update!(name: "Acme")
    inviter = create(:membership, team:, user: create(:onboarded_user, first_name: "Ina"), role_ids: [Role.admin.id])
    invited = Membership.create!(team:, user_email: "invited@example.com")
    [owner, inviter, Invitation.create!(team:, email: "invited@example.com", from_membership: inviter, uuid: SecureRandom.hex, membership: invited)]
  end

  def assert_invitation_works(invitation, from:)
    membership = invitation.membership
    mail = UserMailer.invited(invitation.uuid)
    assert_match(/#{from}\s+has invited you to join/, (mail.html_part || mail).body.decoded)
    reset!
    # The page names the sender when it's opened from another account.
    sign_in create(:onboarded_user)
    get account_invitation_path(invitation.uuid)
    assert_response :success
    assert_select "b", /\A#{from}\s*\z/

    reset!
    newcomer = create(:onboarded_user, email: invitation.email)
    sign_in newcomer
    get account_invitation_path(invitation.uuid)
    assert_response :success
    post accept_account_invitation_path(invitation.uuid)
    assert_equal newcomer, membership.reload.user
  end

  def with_subscription(**attributes)
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_1", **attributes)
      yield stripe
    end
  end

  def add_team
    create(:team).tap { |team| create(:membership, team:, user: @user, role_ids: [Role.admin.id]) }
  end

  def initiated_checkout(id)
    @row.update!(stripe_subscription_id: nil)
    @row.generic_subscription.update!(status: "initiated")
    @row.remember_checkout_session(id)
  end

  def assert_refused
    assert_not @user.destroy
    assert_match(/only admin of #{@team.name}/, @user.errors.full_messages.sole)
    assert_nothing_deleted
  end

  def assert_nothing_deleted
    assert User.exists?(@user.id)
    assert Membership.exists?(user_id: @user.id, team_id: @team.id)
  end

  def assert_only_read(stripe)
    assert_empty stripe.paths.grep_v(/\AGET/)
  end

  def capture_sentry
    errors = []
    original = Sentry.method(:capture_exception)
    Sentry.define_singleton_method(:capture_exception) { |error, **| errors << error }
    yield
    errors
  ensure
    Sentry.define_singleton_method(:capture_exception, original)
  end
end
