# frozen_string_literal: true

require "test_helper"

class LinkHostTest < ActiveSupport::TestCase
  DOMAIN = "example.net"

  setup { ENV["CUSTOMER_DOMAIN_RESERVED"] = "shop, news" }
  teardown { ENV.delete("CUSTOMER_DOMAIN_RESERVED") }

  test "a name is made from the team's name" do
    {
      "Acme Post" => "acme-post", "  Åsa's Café & Co. " => "asas-cafe-co", "ACME--post" => "acme-post", "Studio 54" => "studio-54",
      "xn--acme" => "xn-acme", "-a-" => "a", "Straße" => "strasse", "a" * 60 => "a" * 40, "#{"a" * 39} b" => "a" * 39,
      # Cyrillic а, с, е and Greek ο look like ours.
      "\u0430\u0441m\u0435 p\u03bfst" => "acme-post", "\uff21\uff23\uff2d\uff25" => "acme",
      "" => "sender", nil => "sender", "!!!" => "sender", "日本" => "sender", "Почта" => "sender", "Acme 日本" => "sender"
    }.each do |team_name, name|
      assert_equal name, LinkHost.name_for(team_name), team_name.inspect
      assert_match AllowedHosts::LABEL, name
    end
  end

  test "a name that is reserved, or looks like it, isn't given" do
    (LinkHost::RESERVED + ["Shop", "news", "Supp0rt", "sup-port", "adrnin", "vvvvvv", "bi11ing", "mai1", "Admin 2", "security-", "ѕtаtuѕ", "а\u200bpi"]).each do |team_name|
      assert_equal "sender", LinkHost.name_for(team_name), team_name
    end
    ["Mailers", "Helpful", "Acme Support", "Appleton"].each { |team_name| refute_equal "sender", LinkHost.name_for(team_name) }
  end

  test "a team keeps its name, and nobody else ever gets it" do
    acme = create(:team, name: "Acme")
    assert_equal "acme.example.net", LinkHost.customer_host(acme, DOMAIN)
    acme.update!(name: "Other")
    assert_equal "acme.example.net", LinkHost.customer_host(acme, DOMAIN)
    assert_equal "acme-2.example.net", LinkHost.customer_host(create(:team, name: "ACME"), DOMAIN)

    acme.destroy!
    assert_nil LinkHost.find_by!(host: "acme.example.net").team_id
    assert_equal "acme-3.example.net", LinkHost.customer_host(create(:team, name: "Acme"), DOMAIN)
  end

  test "a name that is in the list as somebody's own host is skipped" do
    LinkHost.remember(create(:team).id, "Acme.example.net")
    assert_equal "acme-2.example.net", LinkHost.customer_host(create(:team, name: "Acme"), DOMAIN)
  end

  test "another domain means another name, and the old one stays" do
    team = create(:team, name: "Acme")
    LinkHost.customer_host(team, DOMAIN)
    assert_equal "acme.example.org", LinkHost.customer_host(team, "example.org")
    assert_equal %w[acme.example.net acme.example.org], LinkHost.where(team: team).pluck(:host).sort
  end

  test "two jobs naming one team at the same moment agree" do
    team = create(:team, name: "Acme")
    other_job_first { LinkHost.create!(team: team, host: "acme.example.net", customer_domain: DOMAIN) }
    assert_equal "acme.example.net", LinkHost.customer_host(team, DOMAIN)
    assert_equal 1, LinkHost.where(team: team).count
  end

  test "two teams that want the same name at the same moment get two" do
    first = create(:team, name: "Acme")
    other_job_first { LinkHost.create!(team: first, host: "acme.example.net", customer_domain: DOMAIN) }
    assert_equal "acme-2.example.net", LinkHost.customer_host(create(:team, name: "Acme"), DOMAIN)
    assert_equal "acme.example.net", LinkHost.customer_host(first, DOMAIN)
  end

  test "remembering a host twice keeps one row, and it is one team's" do
    one, two = create(:team), create(:team)
    assert_equal [true, true, false], [[one, "Email.brand.example"], [one, " email.brand.example. "], [two, "EMAIL.brand.example.."]].map { |team, host| LinkHost.remember(team.id, host) }
    assert_equal [[one.id, "email.brand.example"]], LinkHost.pluck(:team_id, :host)
  end

  test "a team remembering one host twice at the same moment gets one row" do
    team = create(:team)
    other_job_first { LinkHost.create!(team: team, host: "email.brand.example") }
    assert LinkHost.remember(team.id, "email.brand.example")
    assert_equal 1, LinkHost.count
  end

  test "dots and spaces aren't a host" do
    ["", " ", ".", " .. ", "\t. .\n"].each do |nothing|
      assert_equal "", AllowedHosts.plain(nothing)
      assert_raises(ActiveRecord::RecordInvalid) { LinkHost.remember(create(:team).id, nothing) }
    end
    assert_equal "a.example", AllowedHosts.plain("\n A.Example. . ")
  end

  test "a name that only a duplicate has isn't given out" do
    LinkHost.create!(team: create(:team), host: "acme.example.net", duplicate: true)
    assert_equal "acme-2.example.net", LinkHost.customer_host(create(:team, name: "Acme"), DOMAIN)
    assert_raises(ActiveRecord::RecordNotUnique) { LinkHost.create!(team: create(:team), host: "acme-2.example.net", customer_domain: "example.org") }
  end

  private

  # The other job gets in after we looked and before we save.
  def other_job_first(&other)
    LinkHost.define_singleton_method(:exists?) do |*args|
      super(*args).tap do
        singleton_class.remove_method(:exists?)
        other.call
      end
    end
  end
end
