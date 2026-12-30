require "test_helper"
require Rails.root.join("db/migrate/20261230190000_turn_the_email_editor_on_for_every_team")

class TurnTheEmailEditorOnForEveryTeamTest < ActiveSupport::TestCase
  test "every team there is gets the editor, and nothing else changes" do
    team, other = create(:team), create(:team)
    team.update!(email_builder_enabled: false)
    old = team.campaigns.create!(subject: "Notes", body_markdown: "Hi")
    was = [team, other, old].map { |record| record.reload.attributes.except("email_builder_enabled") }

    ActiveRecord::Migration.suppress_messages { TurnTheEmailEditorOnForEveryTeam.new.up }

    assert_equal [true, true], [team, other].map { it.reload.email_builder_enabled }
    assert_equal was, [team, other, old].map { |record| record.reload.attributes.except("email_builder_enabled") }
  end

  test "a new team has it, and it can be turned off for one" do
    team = Team.create!(name: "New")
    assert Team.find_by!(id: team.id).email_builder_enabled
    assert Team.where(id: team.id, email_builder_enabled: true).exists?

    team.update!(email_builder_enabled: false)
    assert_not Team.find_by!(id: team.id).email_builder_enabled
    team.update!(name: "Newer")
    assert_not Team.find_by!(id: team.id).email_builder_enabled
  end
end
