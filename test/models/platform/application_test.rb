require "test_helper"

class Platform::ApplicationTest < ActiveSupport::TestCase
  # MCP clients register through /oauth/register with no team, so Bullet
  # Train saves the agent user but not its membership.
  test "an application registered without a team can be destroyed" do
    application = Platform::Application.create!(
      name: "MCP client",
      redirect_uri: "https://example.com/callback",
      scopes: "mcp:read mcp:write"
    )
    agent_id = application.user.id
    application = Platform::Application.find(application.id)
    assert_nil application.membership

    application.update!(team: create(:team))
    application.destroy!

    assert_not Platform::Application.exists?(application.id)
    assert_not User.exists?(agent_id)
  end
end
