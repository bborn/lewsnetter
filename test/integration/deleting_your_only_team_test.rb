require "test_helper"
require "support/fake_stripe"
require "support/billing_test_helper"

# Someone may delete the only team they have. Their account stays, without a
# team, until they create or join one, or delete it.
class DeletingYourOnlyTeamTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper
  include BillingTestHelper

  def queue_adapter_for_test = ActiveJob::QueueAdapters::TestAdapter.new

  setup do
    # FakeStripe answers here, not the helper's stubs.
    @restore_stripe.reverse_each(&:call).clear
    @user = create(:onboarded_user)
    @team = @user.current_team
    sign_in @user
  end

  test "the button says it's the only one, and afterwards the person has no team" do
    get edit_account_team_url(@team)
    assert_select "a[data-turbo-confirm*='your only team'][href=?]", account_team_path(@team, only_team: true)

    delete_only_team
    assert_not Team.exists?(@team.id)
    assert_redirected_to new_account_team_url
    follow_redirect!
    assert_response :success
    assert_select "body", /The team was deleted\..*#{Regexp.escape(@user.email)} isn't in a team right now/m
    assert_select "form[action='#{account_teams_path}'] input[name='team[name]']"
    assert_select "form[action='#{user_registration_path}'][data-turbo-confirm*='#{@user.email}'], form[action='#{user_registration_path}'] [data-turbo-confirm*='#{@user.email}']"
  end

  test "a page or program that didn't say so changes nothing" do
    delete account_team_url(@team)
    assert_redirected_to edit_account_team_url(@team)
    assert_equal I18n.t("account.teams.deletion.only_team"), flash[:alert]

    [nil, "", "false", "0"].each do |answer|
      delete account_team_url(@team, format: :json), params: {only_team: answer}
      assert_response :unprocessable_entity
      assert_match(/only_team=true/, response.parsed_body["base"].first)
    end
    assert Team.exists?(@team.id)

    delete account_team_url(@team, format: :json), params: {only_team: true}
    assert_response :no_content
    assert_not Team.exists?(@team.id)
  end

  test "somebody else can't, and neither can a teammate who isn't an admin" do
    editor = create(:onboarded_user)
    editor.memberships.destroy_all
    create(:membership, team: @team, user: editor, role_ids: [Role.find_by_key("editor").id])
    [create(:onboarded_user), editor].each do |other|
      sign_in other
      delete_only_team
      assert Team.exists?(@team.id), other.email
    end
  end

  test "every page leads to the one for a person without a team, also after signing in again" do
    delete_only_team
    sign_out @user
    post user_session_url, params: {user: {email: @user.email, password: @user.password}}
    ["/", account_dashboard_url, account_teams_url, edit_account_user_url(@user)].each do |url|
      get url
      3.times { follow_redirect! if response.redirect? }
      assert_equal [new_account_team_path, 200], [path, status], url
    end
    [account_team_url(@team), account_team_campaigns_url(@team), "/admin/avo"].each do |url|
      get url
      assert_response :not_found, url
    end
  end

  test "they can create a new team" do
    delete_only_team
    get account_dashboard_url
    post account_teams_url, params: {team: {name: "Second try", time_zone: "UTC"}}
    team = @user.reload.teams.sole
    assert_equal ["Second try", team], [team.name, @user.current_team]
    assert team.memberships.sole.admin?
    follow_redirect!
    3.times { follow_redirect! if response.redirect? }
    assert_response :success
  end

  test "they can accept an invitation" do
    delete_only_team
    host = create(:onboarded_user)
    membership = host.current_team.memberships.create!(user_email: @user.email, role_ids: ["editor"])
    invitation = host.current_team.invitations.create!(email: @user.email, from_membership: host.memberships.first, membership: membership)
    get account_invitation_url(invitation.uuid)
    assert_response :success
    get accept_account_invitation_url(invitation.uuid)
    assert_equal host.current_team, @user.reload.current_team
  end

  test "they can delete their account" do
    delete_only_team
    delete user_registration_url
    assert_not User.exists?(@user.id)
    get account_dashboard_url
    assert_redirected_to new_user_session_url
  end

  test "an app they had connected gets no answer, and none can be tied to a team" do
    app = create(:platform_application, team: @team)
    token = Doorkeeper::AccessToken.create!(resource_owner_id: @user.id, application: app, scopes: "read write", token: SecureRandom.hex).token
    answers = lambda do
      [["/mcp/messages", :post, {jsonrpc: "2.0", id: 1, method: "tools/list"}.to_json], ["/api/v1/teams", :get, nil]].map do |url, verb, body|
        public_send(verb, url, params: body, headers: {"Authorization" => "Bearer #{token}", "Content-Type" => "application/json"})
        response.status
      end
    end
    assert_equal [200, 200], answers.call
    delete_only_team
    assert_equal [401, 404], answers.call
    assert_nil Oauth::ApplicationTeamBinder.bind(application: create(:platform_application, team: nil), resource_owner: @user.reload)
  end

  test "a teammate whose only team it was is asked the same, one with another team isn't" do
    mate, busy = Array.new(2) { create(:onboarded_user) }
    mate.memberships.destroy_all
    [mate, busy].each { create(:membership, team: @team, user: it, user_email: it.email) }
    busy.update!(current_team: @team)
    delete_only_team
    sign_in mate
    get new_account_team_url
    assert_select "form[action='#{user_registration_path}']"
    sign_in busy
    get new_account_team_url
    assert_select "form[action='#{user_registration_path}']", false
    get account_dashboard_url
    3.times { follow_redirect! if response.redirect? }
    assert_equal [account_team_path(busy.teams.sole), 200], [path, status]
  end

  test "with a subscription, the list shows how it goes, until the team is gone" do
    subscribe
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_1")
      delete_only_team
      assert_redirected_to account_teams_url
      follow_redirect!
      assert_select "[data-controller=reload]", /cancelling this team's subscription/
      perform_enqueued_jobs(only: DeleteTeamJob)
      assert_equal ["sub_1"], stripe.cancelled
      assert_nil @user.reload.current_team
      get account_teams_url
      assert_redirected_to new_account_team_url
    end
  end

  test "when Stripe can't end the subscription, the team and the person's place in it stay" do
    subscribe
    FakeStripe.run do |stripe|
      stripe.add_subscription("sub_1")
      stripe.fail_with(500, type: "api_error", message: "down")
      delete_only_team
      perform_enqueued_jobs(only: DeleteTeamJob)
      get account_teams_url
      assert_select "[role=alert]", /couldn't cancel this team's subscription, so nothing was deleted/
      assert_equal @team, @user.reload.current_team

      travel 25.hours
      get account_teams_url
      assert_redirected_to account_team_url(@team), "an old failure is over"
    end
  end

  test "where only invited people can create teams, the page says so and offers the rest" do
    delete_only_team
    ENV["INVITATION_KEYS"], before = "key", ENV["INVITATION_KEYS"]
    get new_account_team_url
    assert_select "input[name='team[name]']", false
    assert_select "p", I18n.t("teams.notifications.invitation_only")
    assert_select "h3", ["Accept an invitation", "Log out", "Delete your account"].size
    assert_select "form[action='#{user_registration_path}']"
  ensure
    ENV["INVITATION_KEYS"] = before
  end

  private

  def delete_only_team = delete(account_team_url(@team, only_team: true))

  def subscribe = create_stripe_subscription(@team, stripe_subscription_id: "sub_1")
end
