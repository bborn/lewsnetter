require "test_helper"

class TeamTest < ActiveSupport::TestCase
  test "destroy removes campaigns before their segments" do
    team = create(:team)
    segment = create(:segment, team: team)
    campaign = create(:campaign, team: team, segment: segment)

    team.destroy!

    assert_not Team.exists?(team.id)
    assert_not Campaign.exists?(campaign.id)
    assert_not Segment.exists?(segment.id)
  end
end
