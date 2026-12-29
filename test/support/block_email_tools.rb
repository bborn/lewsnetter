# A team with the block email editor, and its tools.
module BlockEmailTools
  def self.included(base)
    base.setup do
      @user = create(:onboarded_user)
      @team = @user.current_team
      @team.update!(email_builder_enabled: true)
      @ctx = Mcp::Tool::Context.new(user: @user, team: @team)
      @stranger = create(:onboarded_user).current_team
      @stranger.update!(email_builder_enabled: true)
    end
  end

  def call(tool, **arguments) = tool.new.invoke(arguments: arguments.deep_stringify_keys, context: @ctx)

  def refusal(tool, **arguments) = assert_raises(Mcp::Tool::ArgumentError) { call(tool, **arguments) }.message

  def draft(team = @team, **attributes)
    team.campaigns.create!(subject: "Bowls", body_blocks: JSON.parse(file_fixture("email_blocks/shop.json").read), **attributes)
  end

  def revision(campaign) = EmailBlocks::Autosave.revision(campaign.reload)

  def member
    create(:onboarded_user).tap { |user| create(:membership, team: @team, user: user) }
  end
end
