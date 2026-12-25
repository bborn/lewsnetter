require "test_helper"

class Account::TeamsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = FactoryBot.create(:onboarded_user)
    sign_in @user
    @team = @user.current_team
  end

  test "should get redirect to team homepage" do
    get account_teams_url
    assert_redirected_to account_team_path(@team)
  end

  test "should get index" do
    @user.teams << create(:team)
    get account_teams_url
    assert_response :success
  end

  test "should get new" do
    get new_account_team_url
    assert_response :success
  end

  test "should create team" do
    skip if invitation_only?
    assert_difference("Team.count") do
      post account_teams_url, params: {team: {name: @team.name}}
    end
    assert_redirected_to account_team_url(Team.last)
  end

  test "should show team" do
    get account_team_url(@team)
    assert_response :success
  end

  test "should get edit" do
    get edit_account_team_url(@team)
    assert_response :success
  end

  test "should update team" do
    patch account_team_url(@team), params: {team: {name: @team.name}}
    assert_redirected_to account_team_url(@team)
  end

  test "the marketing send gap is off by default and set from the team form" do
    assert_nil @team.marketing_send_gap_hours

    get edit_account_team_url(@team)
    assert_select "input[name=?]", "team[marketing_send_gap_hours]"

    patch account_team_url(@team), params: {team: {marketing_send_gap_hours: "48"}}
    assert_redirected_to account_team_url(@team)
    assert_equal 48, @team.reload.marketing_send_gap_hours

    patch account_team_url(@team), params: {team: {marketing_send_gap_hours: ""}}
    assert_nil @team.reload.marketing_send_gap_hours
  end

  test "deleting a team that can't be deleted reports the error and keeps the team" do
    other_team = create(:team)
    create(:membership, team: other_team, user: @user, role_ids: [Role.admin.id])
    blocker = ->(team) do
      if team.id == other_team.id
        team.errors.add(:base, "Team is still in use")
        throw :abort
      end
    end
    Team.set_callback(:destroy, :before, blocker)

    assert_no_difference("Team.count") do
      delete account_team_url(other_team)
    end
    assert_redirected_to edit_account_team_url(other_team)
    assert_equal "Team is still in use", flash[:alert]

    assert_no_difference("Team.count") do
      delete account_team_url(other_team, format: :json)
    end
    assert_response :unprocessable_entity
    assert_equal ["Team is still in use"], response.parsed_body["base"]
  ensure
    Team.skip_callback(:destroy, :before, blocker)
  end

  test "deleting your only team over JSON is refused" do
    assert_no_difference("Team.count") do
      delete account_team_url(@team, format: :json)
    end
    assert_response :unprocessable_entity
    assert_equal [I18n.t("account.teams.notifications.cannot_delete_last_team")], response.parsed_body["base"]
  end

  test "deleting a team redirects to the team list" do
    other_team = create(:team)
    create(:membership, team: other_team, user: @user, role_ids: [Role.admin.id])

    assert_difference("Team.count", -1) do
      delete account_team_url(other_team)
    end
    assert_redirected_to account_teams_url
  end

  test "a team with a sync token can be deleted" do
    other_team = create(:team)
    create(:membership, team: other_team, user: @user, role_ids: [Role.admin.id])
    post account_team_create_sync_app_developers_url(other_team)
    application = Platform::Application.find_by!(team: other_team)
    agent_id = application.user.id

    assert_difference("Team.count", -1) do
      delete account_team_url(other_team)
    end
    assert_redirected_to account_teams_url
    assert_not Platform::Application.exists?(application.id)
    assert_not User.exists?(agent_id)
  end

  test "a negative marketing send gap is refused" do
    patch account_team_url(@team), params: {team: {marketing_send_gap_hours: "-5"}}
    assert_response :unprocessable_entity
    assert_nil @team.reload.marketing_send_gap_hours
  end
end
