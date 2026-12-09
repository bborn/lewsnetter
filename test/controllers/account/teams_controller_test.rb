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

  test "a negative marketing send gap is refused" do
    patch account_team_url(@team), params: {team: {marketing_send_gap_hours: "-5"}}
    assert_response :unprocessable_entity
    assert_nil @team.reload.marketing_send_gap_hours
  end
end
