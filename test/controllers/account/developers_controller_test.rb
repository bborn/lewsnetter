# frozen_string_literal: true

require "test_helper"

class Account::DevelopersControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = FactoryBot.create(:onboarded_user)
    @team = @user.current_team
    sign_in @user
  end

  test "setup snippet emits a team_slug value accepted by the push API when team.slug is nil" do
    assert_nil @team.slug

    emitted_slug = fetched_snippet_team_slug(@team)
    assert_equal @team.to_param, emitted_slug

    post_bulk_with_sync_token(@team, emitted_slug)
    assert_response :ok
    assert_equal 1, response.parsed_body["created"]
  end

  test "setup snippet emits team.to_param even when team.slug is populated" do
    @team.update!(slug: "acme-corp")

    emitted_slug = fetched_snippet_team_slug(@team)
    assert_equal @team.to_param, emitted_slug

    post_bulk_with_sync_token(@team, emitted_slug)
    assert_response :ok
    assert_equal 1, response.parsed_body["created"]
  end

  private

  def fetched_snippet_team_slug(team)
    get account_team_developers_path(team)
    assert_response :ok

    match = response.body.match(/c\.team_slug\s*=\s*"([^"]*)"/)
    assert match, "expected initializer snippet to include c.team_slug"
    match[1]
  end

  def post_bulk_with_sync_token(team, team_slug)
    app = Platform::Application.create!(
      team: team,
      name: "Test Sync",
      redirect_uri: "urn:ietf:wg:oauth:2.0:oob",
      scopes: "read write delete"
    )
    token = Doorkeeper::AccessToken.create!(
      application: app,
      resource_owner_id: @user.id,
      scopes: "read write delete"
    )

    post "/api/v1/teams/#{team_slug}/subscribers/bulk",
      params: {external_id: "u_1", email: "alice@example.com", name: "Alice"}.to_json,
      headers: {
        "Authorization" => "Bearer #{token.token}",
        "Content-Type" => "application/x-ndjson"
      }
  end
end
