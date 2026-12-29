require "test_helper"
require "support/host_settings"
require Rails.root.join("db/migrate/20261229080000_create_link_hosts").to_s

# Runs the migration over again, on the hosts teams have now.
class CreateLinkHostsTest < ActiveSupport::TestCase
  include HostSettings

  setup do
    @one = create(:team)
    @two = create(:team)
    @three = create(:team)
  end

  # It made the table without the columns that came later.
  teardown { LinkHost.reset_column_information }

  test "lists the hosts in use, and names a team whose host the app keeps for itself" do
    # As a database could hold them today: nothing checked them.
    {@one => " Email.Brand.EXAMPLE ", @two => "email.brand.example", @three => ""}.each do |team, host|
      config = Team::SesConfiguration.find_or_create_by!(team: team)
      # Past the model, which tidies it.
      Team::SesConfiguration.where(id: config.id).update_all(["unsubscribe_host = ?", host])
    end

    set("ALLOWED_HOSTS" => "email.brand.example")
    output = rerun

    assert_equal [[@one.id, "email.brand.example", nil], [@two.id, "email.brand.example", nil]],
      LinkHost.order(:team_id).pluck(:team_id, :host, :customer_domain)
    assert_includes output, "Team #{@one.id}'s link host is one of the app's own hosts"
    assert_includes output, "Team #{@two.id}'s"
    refute_includes output, "Team #{@three.id}'s"
    refute_includes output.downcase, "brand.example", "a customer's host stays out of the deploy log"
  end

  test "says nothing when no host clashes" do
    Team::SesConfiguration.find_or_create_by!(team: @one).update_columns(unsubscribe_host: "email.brand.example")

    refute_includes rerun, "Team"
  end

  private

  def rerun
    migration = CreateLinkHosts.new
    capture_io do
      migration.migrate(:down)
      migration.migrate(:up)
    end.first
  end
end
