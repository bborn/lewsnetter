require "controllers/api/v1/test"

# Company sync at the api/v1 bulk seam.
#
# Source apps (Intercom-style) carry each subscriber's company inline as a
# `company` block on the subscriber payload. The bulk endpoint find-or-creates
# the Company (keyed on external_id, scoped to the team), merges its custom
# attributes, and links the subscriber — no separate company endpoint needed.
#
# Extends Api::V1::Test (gives @user/@team/access_token) rather than the
# scaffold-generated SubscribersControllerTest, whose setup depends on a
# :subscriber factory this app doesn't define.
class Api::V1::SubscribersCompanySyncTest < Api::V1::Test
  def post_bulk(*rows)
    body = rows.map(&:to_json).join("\n") + "\n"
    post "/api/v1/teams/#{@team.id}/subscribers/bulk",
      params: body,
      headers: {"CONTENT_TYPE" => "application/x-ndjson", "Authorization" => "Bearer #{access_token}"}
  end

  test "bulk upsert rejects non-object attributes and keeps stored ones" do
    existing = @team.subscribers.create!(external_id: "existing", email: "existing@example.test", custom_attributes: {"plan" => "paid"})
    post_bulk(
      {external_id: "existing", attributes: {plan: "free"}.to_json},
      {external_id: "existing", attributes: ["invalid"]},
      {external_id: "existing", attributes: nil},
      {external_id: "new", email: "new@example.test", custom_attributes: nil}
    )

    errors = response.parsed_body["errors"]
    assert_equal [1, 2, 3, 4], errors.map { |error| error["line"] }
    assert_equal ["attributes must be an object"], errors.map { |error| error["error"] }.uniq
    assert_equal 0, response.parsed_body["created"] + response.parsed_body["updated"]
    assert_equal({"plan" => "paid"}, existing.reload.custom_attributes)
    assert_nil @team.subscribers.find_by(external_id: "new")

    post_bulk(external_id: "existing", attributes: {})
    assert_empty response.parsed_body["errors"]
    assert_equal({}, existing.reload.custom_attributes)
  end

  test "bulk upsert creates and links a company from the inline company block" do
    assert_difference -> { @team.companies.count }, 1 do
      post_bulk(
        external_id: "u-100",
        email: "owner@acme.test",
        subscribed: true,
        company: {external_id: "t-100", name: "Acme", attributes: {plan: "pro", tenant_type: "brand", tabs_enabled: "billing,reports"}}
      )
    end
    assert_response :success

    company = @team.subscribers.find_by!(external_id: "u-100").company
    assert_not_nil company
    assert_equal "t-100", company.external_id
    assert_equal "Acme", company.name
    assert_equal "brand", company.custom_attributes["tenant_type"]
    assert_equal "pro", company.custom_attributes["plan"]
    # the generic attribute normalizer applies to company attrs too (CSV -> array)
    assert_equal ["billing", "reports"], company.custom_attributes["tabs_enabled"]
  end

  test "bulk upsert reuses an existing company by external_id and merges attributes" do
    existing = @team.companies.create!(external_id: "t-200", name: "Beta", custom_attributes: {"plan" => "free"})

    assert_no_difference -> { @team.companies.count } do
      post_bulk(
        {external_id: "u-201", email: "a@beta.test", subscribed: true,
         company: {external_id: "t-200", name: "Beta Inc", attributes: {tenant_type: "brand"}}},
        {external_id: "u-202", email: "b@beta.test", subscribed: true,
         company: {external_id: "t-200", attributes: {plan: "pro"}}}
      )
    end
    assert_response :success

    existing.reload
    assert_equal "Beta Inc", existing.name # later name wins; an absent name keeps the prior one
    assert_equal "brand", existing.custom_attributes["tenant_type"]
    assert_equal "pro", existing.custom_attributes["plan"] # merged; prior value overwritten, not dropped
    linked = %w[u-201 u-202].map { |x| @team.subscribers.find_by!(external_id: x).company_id }
    assert_equal [existing.id], linked.uniq
  end

  test "bulk upsert with a company block lacking an external_id leaves the subscriber unlinked" do
    assert_no_difference -> { @team.companies.count } do
      post_bulk(external_id: "u-250", email: "n@example.test", subscribed: true, company: {name: "No ID"})
    end
    assert_response :success
    assert_nil @team.subscribers.find_by!(external_id: "u-250").company_id
  end

  test "bulk upsert without a company block leaves the subscriber unlinked (no regression)" do
    post_bulk(external_id: "u-300", email: "solo@example.test", subscribed: true)
    assert_response :success
    assert_nil @team.subscribers.find_by!(external_id: "u-300").company_id
  end

  test "a failed subscriber create does not leave its inline company behind" do
    post_bulk(
      {external_id: "bad", company: {external_id: "orphan", name: "Orphan"}},
      {external_id: "good", email: "good@example.test", company: {external_id: "good", name: "Good"}}
    )

    assert_response :success
    assert_not @team.companies.exists?(external_id: "orphan")
    assert_not @team.subscribers.exists?(external_id: "bad")
    assert_equal "good", @team.subscribers.find_by!(external_id: "good").company.external_id
    assert_equal [2, 1, 0], response.parsed_body.values_at("processed", "created", "updated")
    assert_equal [1], response.parsed_body.fetch("errors").pluck("line")
  end

  test "a failed subscriber update rolls back company merges without undoing adjacent rows" do
    company = @team.companies.create!(external_id: "existing", name: "Original", custom_attributes: {"plan" => "free"})
    subscriber = @team.subscribers.create!(external_id: "bad", email: "existing@example.test", company: company)

    post_bulk(
      {external_id: "before", email: "before@example.test"},
      {external_id: "bad", email: "", company: {external_id: "existing", name: "Changed", attributes: {plan: "pro"}}},
      {external_id: "after", email: "after@example.test"}
    )

    assert_response :success
    assert_equal "Original", company.reload.name
    assert_equal({"plan" => "free"}, company.custom_attributes)
    assert_equal "existing@example.test", subscriber.reload.email
    assert_equal %w[after before], @team.subscribers.where(external_id: %w[before after]).order(:external_id).pluck(:external_id)
    assert_equal [3, 2, 0], response.parsed_body.values_at("processed", "created", "updated")
    assert_equal [2], response.parsed_body.fetch("errors").pluck("line")
  end

  test "bulk company block strips HTML from the company name on create and update" do
    post_bulk(external_id: "u1", email: "u1@example.test",
      company: {external_id: "co1", name: %(Acme <a href="https://evil.example">Sign in</a>)})
    assert_empty response.parsed_body["errors"]
    assert_equal "Acme Sign in", @team.companies.find_by!(external_id: "co1").name

    post_bulk(external_id: "u1", email: "u1@example.test",
      company: {external_id: "co1", name: "<img src=x onerror=alert(1)>Acme 2"})
    assert_equal "Acme 2", @team.companies.find_by!(external_id: "co1").name
  end
end
