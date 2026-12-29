require "test_helper"
require "support/host_settings"
require Rails.root.join("db/migrate/20261229083000_give_each_link_host_one_team").to_s

# Runs the migration over again, on rows as they were before it.
class GiveEachLinkHostOneTeamTest < ActiveSupport::TestCase
  include HostSettings

  HOST = "email.brand.example"

  setup do
    @one, @two, @three = Array.new(3) { create(:team) }
    @indexes = indexes
    migrate(:down)
  end

  teardown { LinkHost.reset_column_information }

  test "the first team keeps a shared host, and the others' rows stay as duplicates" do
    listed(@two, HOST)
    listed(@one, "#{HOST}.")
    listed(@three, HOST)
    listed(@three, "other.example")
    setting(@one, "Email.Brand.example.")
    output = migrate(:up)

    assert_equal [[@two.id, HOST, false], [@one.id, HOST, true], [@three.id, HOST, true], [@three.id, "other.example", false]], list
    assert_includes output, "Team #{@one.id}'s link host belongs to team #{@two.id} already. Kept so its old links open; give team #{@one.id} another one."
    assert_match(/Team #{@three.id}'s link host belongs to team #{@two.id} already\. Kept so its old links open\.$/, output, "it uses another one now")
    refute_match(/Team #{@two.id}'s/, output)
    refute_match(/example/i, output, "a customer's host stays out of the deploy log")
  end

  test "a host nobody shares is only written in one form" do
    listed(@one, "#{HOST}..")
    listed(@one, HOST)
    listed(@two, "two.example")
    listed(@three, ".")
    output = migrate(:up)
    assert_equal [[@one.id, HOST, false], [@two.id, "two.example", false]], list
    refute_match(/Team \d|example/, output)
  end

  test "a deleted team keeps its host, and its rows stay" do
    2.times { listed(nil, HOST) }
    listed(@one, HOST)
    assert_includes migrate(:up), "Team #{@one.id}'s link host belongs to a deleted team already."
    assert_equal [[nil, HOST, false], [nil, HOST, true], [@one.id, HOST, true]], list
  end

  test "a name the app gave out stays its team's" do
    listed(@one, "acme.example.net.")
    listed(@two, "acme.example.net", "example.net")
    migrate(:up)
    assert_equal [[@one.id, "acme.example.net", true], [@two.id, "acme.example.net", false]], list
  end

  test "a host in the settings without a row gets one" do
    listed(@one, HOST)
    setting(@one, HOST)
    setting(@two, " Email.Brand.EXAMPLE. ")
    setting(@three, "three.example")
    assert_includes migrate(:up), "give team #{@two.id} another one"
    assert_equal [[@one.id, HOST, false], [@two.id, HOST, true], [@three.id, "three.example", false]], list
  end

  test "an empty table, blank settings, and down and up again" do
    setting(@one, "")
    setting(@two, " . ")
    migrate(:up)
    assert_empty list
    assert_equal @indexes, indexes

    listed(@one, HOST)
    LinkHost.create!(team: @two, host: HOST, duplicate: true)
    before = list
    migrate(:down)
    refute_includes LinkHost.column_names, "duplicate"
    migrate(:up)
    assert_equal before, list
    assert_equal @indexes, indexes
  end

  private

  def migrate(direction)
    capture_io { GiveEachLinkHostOneTeam.new.migrate(direction) }.first.tap { LinkHost.reset_column_information }
  end

  def list = LinkHost.order(:id).pluck(:team_id, :host, :duplicate)

  def indexes = LinkHost.connection.indexes("link_hosts").map { [it.name, it.columns, it.unique, it.where] }.sort_by(&:first)

  # Past the models, which tidy what they save.
  def listed(team, host, customer_domain = nil)
    LinkHost.connection.execute(LinkHost.sanitize_sql(["INSERT INTO link_hosts (team_id, host, customer_domain, created_at) VALUES (?, ?, ?, ?)", team&.id, host, customer_domain, Time.current]))
  end

  def setting(team, host)
    config = Team::SesConfiguration.find_or_create_by!(team: team)
    Team::SesConfiguration.where(id: config.id).update_all(["unsubscribe_host = ?", host])
  end
end
