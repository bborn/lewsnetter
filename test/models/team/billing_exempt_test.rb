require "test_helper"

class Team::BillingExemptTest < ActiveSupport::TestCase
  setup do
    @original = ENV["BILLING_EXEMPT_EMAILS"]
  end

  teardown do
    ENV["BILLING_EXEMPT_EMAILS"] = @original
  end

  def team_with_member(email:, verified:)
    user = create(:onboarded_user, email: email, email_verified: verified)
    user.current_team
  end

  test "an unverified member on an exact entry does not exempt the team" do
    ENV["BILLING_EXEMPT_EMAILS"] = "ops@lewsnetter.test"
    refute team_with_member(email: "ops@lewsnetter.test", verified: false).billing_exempt?
  end

  test "a verified member on an exact entry exempts the team" do
    ENV["BILLING_EXEMPT_EMAILS"] = " Ops@Lewsnetter.test , other@lewsnetter.test"
    assert team_with_member(email: "ops@lewsnetter.test", verified: true).billing_exempt?
  end

  test "an underscore in an exact entry is not a wildcard" do
    ENV["BILLING_EXEMPT_EMAILS"] = "o_s@lewsnetter.test"
    refute team_with_member(email: "ops@lewsnetter.test", verified: true).billing_exempt?
  end

  test "a percent sign in an exact entry is not a wildcard" do
    ENV["BILLING_EXEMPT_EMAILS"] = "%@lewsnetter.test"
    refute team_with_member(email: "ops@lewsnetter.test", verified: true).billing_exempt?
  end

  test "a domain entry only counts verified members" do
    ENV["BILLING_EXEMPT_EMAILS"] = "@lewsnetter.test"
    refute team_with_member(email: "a@lewsnetter.test", verified: false).billing_exempt?
    assert team_with_member(email: "b@lewsnetter.test", verified: true).billing_exempt?
    refute team_with_member(email: "c@other.test", verified: true).billing_exempt?
  end

  test "metacharacters in a domain entry match literally" do
    ENV["BILLING_EXEMPT_EMAILS"] = "@lews_etter.test"
    refute team_with_member(email: "a@lewsnetter.test", verified: true).billing_exempt?
    assert team_with_member(email: "b@lews_etter.test", verified: true).billing_exempt?
  end

  test "an empty or bare-@ list exempts nobody" do
    ENV["BILLING_EXEMPT_EMAILS"] = " , @"
    refute team_with_member(email: "a@lewsnetter.test", verified: true).billing_exempt?
  end
end
