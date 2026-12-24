require "test_helper"

class Account::TeamVariablesControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = FactoryBot.create(:onboarded_user)
    sign_in @user
    @team = @user.current_team
    @team.subscribers.create!(email: "ada@example.com", name: "Ada Lovelace")
  end

  test "lists name with the full name as its sample, ahead of first_name" do
    get account_team_variables_url(@team, format: :json)
    assert_response :success

    rows = response.parsed_body
    names = rows.map { it["name"] }
    assert_equal %w[name first_name last_name email external_id unsubscribe_url], names.first(6)
    assert_equal "Ada Lovelace", rows.find { it["name"] == "name" }["sample"]
  end
end
