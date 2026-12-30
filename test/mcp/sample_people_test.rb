require "test_helper"

# What agents are told about the people a new team starts with.
class Mcp::SamplePeopleTest < ActiveSupport::TestCase
  setup do
    user = create(:onboarded_user)
    @team = user.current_team
    @context = Mcp::Tool::Context.new(user: user, team: @team)
    Teams::SampleDataSeeder.new(@team).send(:seed_subscribers)
  end

  test "counts leave them out and say how many there are" do
    @team.subscribers.create!(email: "ann@example.com", custom_attributes: {"plan" => "growth"})
    assert_equal({count: 1, sample_people: 5}, call(Mcp::Tools::Subscribers::Count, "subscribed" => true))

    growth = @team.segments.create!(name: "Growth", predicate: "json_extract(subscribers.custom_attributes, '$.plan') = 'growth'")
    counted = call(Mcp::Tools::Segments::CountMatching, "id" => growth.id)
    assert_equal [1, 2, 1], counted.values_at(:count, :sample_people, :total_team_subscribers)
    seen = call(Mcp::Tools::Segments::SampleMatching, "id" => growth.id)
    assert_equal [1, 2, [true, true, false]], [*seen.values_at(:total_matching, :sample_people), seen[:sample].pluck(:sample)]
    assert_equal 1, call(Mcp::Tools::Segments::Get, "id" => growth.id).to_s[/estimated_count: (\d+)/, 1].to_i
  end

  test "a send to nobody but them is refused, and works with a real person" do
    campaign = @team.campaigns.create!(subject: "News", status: "draft", plain_text_only: true,
      body_markdown: "Hello#{EMAIL_FOOTER}", sender_address: create(:sender_address, team: @team))
    arguments = {"id" => campaign.id, "all_subscribers" => true}
    error = assert_raises(Mcp::Tool::ArgumentError) { call(Mcp::Tools::Campaigns::SendNow, arguments) }
    assert_match "never mailed", error.message
    assert_equal "draft", campaign.reload.status

    @team.subscribers.create!(email: "ann@example.com")
    assert_equal 1, call(Mcp::Tools::Campaigns::SendNow, arguments)[:subscriber_count]
  end

  private

  def call(tool, arguments) = tool.new.invoke(arguments: arguments, context: @context)
end
