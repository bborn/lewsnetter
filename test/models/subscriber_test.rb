require "test_helper"

class SubscriberTest < ActiveSupport::TestCase
  setup do
    @team = create(:team)
  end

  test "blank external IDs do not collide within a team" do
    ["", "", "  "].each_with_index do |value, index|
      subscriber = @team.subscribers.create!(email: "reader#{index}@example.com", external_id: value)
      assert_nil subscriber.reload.external_id
    end
    @team.subscribers.create!(email: "first@example.com", external_id: "customer")
    duplicate = @team.subscribers.build(email: "other@example.com", external_id: "customer")
    assert_not duplicate.valid?
    assert duplicate.errors.added?(:external_id, :taken, value: "customer")
  end

  test "a blank external ID lookup doesn't match a subscriber without one" do
    @team.subscribers.create!(email: "reader@example.com")

    assert_nil @team.subscribers.find_by(external_id: "")
    assert_nil @team.subscribers.find_by(external_id: " ")
  end

  test "company is optional" do
    sub = @team.subscribers.create!(email: "a@b.com")
    assert_nil sub.company
    assert sub.valid?
  end

  test "can associate a subscriber with a company on the same team" do
    company = @team.companies.create!(name: "Destination DC", intercom_id: "co-1")
    sub = @team.subscribers.create!(email: "lauren@destdc.com", company: company)
    assert_equal company, sub.reload.company
    assert_includes company.subscribers, sub
  end

  test "email is stored stripped and lowercase" do
    sub = @team.subscribers.create!(email: "  Jane@Example.com ")
    assert_equal "jane@example.com", sub.reload.email
    assert_equal "example.com", sub.email_domain
  end

  test "updating the email lowercases it too" do
    sub = @team.subscribers.create!(email: "jane@example.com")
    sub.update!(email: "Jane.Doe@Example.com")
    assert_equal "jane.doe@example.com", sub.reload.email
  end

  test "find_by on the lowercase form matches a normally created subscriber" do
    sub = @team.subscribers.create!(email: "Jane@Example.com")
    assert_equal sub, @team.subscribers.find_by(email: "JANE@example.com")
  end

  test "with_email matches any capitalization of a lowercase row" do
    sub = @team.subscribers.create!(email: "jane@example.com")
    ["jane@example.com", "Jane@Example.com", " JANE@EXAMPLE.COM "].each do |typed|
      assert_equal [sub], @team.subscribers.with_email(typed).to_a, typed
    end
  end

  test "with_email matches a legacy row stored with capitals" do
    legacy = create_legacy_subscriber(@team, "Jane@Example.com")
    assert_equal "Jane@Example.com", legacy.email

    ["jane@example.com", "Jane@Example.com", "JANE@EXAMPLE.COM", "jane@Example.com"].each do |typed|
      assert_equal [legacy], @team.subscribers.with_email(typed).to_a, typed
    end
  end

  test "with_email matches legacy rows with the common capitalizations" do
    ["Jane.Doe@Example.com", "JANE.DOE@EXAMPLE.COM", "Jane.doe@example.com", "jane.doe@Example.com"].each_with_index do |stored, i|
      legacy = create_legacy_subscriber(@team, stored, external_id: "l#{i}")
      assert_equal [legacy], @team.subscribers.with_email("jane.doe@example.com").to_a, stored
      legacy.destroy
    end
  end

  test "with_email doesn't match other addresses or other teams" do
    @team.subscribers.create!(email: "jane@example.com")
    create(:team).subscribers.create!(email: "jane@example.com")
    create_legacy_subscriber(create(:team), "Jane@Example.com")

    assert_empty @team.subscribers.with_email("june@example.com")
    assert_equal 1, @team.subscribers.with_email("JANE@example.com").count
  end

  test "with_email with a blank address matches nothing" do
    @team.subscribers.create!(email: "jane@example.com")
    assert_empty @team.subscribers.with_email(nil)
    assert_empty @team.subscribers.with_email("  ")
  end

  test "with_email takes several addresses" do
    a = @team.subscribers.create!(email: "a@example.com")
    b = create_legacy_subscriber(@team, "B@Example.com")
    @team.subscribers.create!(email: "c@example.com")
    assert_equal [a, b].sort_by(&:id), @team.subscribers.with_email("A@example.com", "b@example.com").order(:id).to_a
  end

  test "find_by_email returns the oldest of a legacy row and a lowercase row" do
    legacy = create_legacy_subscriber(@team, "Jane@Example.com", external_id: "old")
    @team.subscribers.create!(email: "jane@example.com", external_id: "new")
    assert_equal legacy, @team.subscribers.find_by_email("jane@example.com")
    assert_equal legacy, @team.subscribers.find_by_email("Jane@Example.com")
  end

  test "find_by_email returns nil when nothing matches" do
    assert_nil @team.subscribers.find_by_email("nobody@example.com")
    assert_nil @team.subscribers.find_by_email("")
  end
end
