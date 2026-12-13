require "test_helper"

class SegmentTest < ActiveSupport::TestCase
  setup do
    @team = create(:team)
  end

  test "a sequence needs its trigger segment until the trigger changes" do
    segment = create(:segment, team: @team)
    sequence = create(:sequence, team: @team, trigger_type: "segment", trigger_segment: segment)

    assert_not segment.destroy
    assert_not_empty segment.errors[:base]
    assert_equal segment, sequence.reload.trigger_segment

    sequence.update!(trigger_type: "event", trigger_event_name: "joined")
    segment.reload.destroy!
    assert_nil sequence.reload.trigger_segment_id
  end

  test "a team can be destroyed with a live segment trigger" do
    segment = create(:segment, team: @team)
    create(:sequence, :live, team: @team, trigger_type: "segment", trigger_segment: segment)

    assert_not segment.destroy
    assert_difference -> { Sequence.count }, -1 do
      @team.destroy!
    end
  end

  test "the database clears goal references when deletion skips callbacks" do
    segment = create(:segment, team: @team)
    sequence = create(:sequence, team: @team, goal_segment: segment)

    segment.delete

    assert_nil sequence.reload.goal_segment_id
  end

  test "destroying a goal segment clears it and leaves the sequence valid" do
    segment = create(:segment, team: @team)
    sequence = create(:sequence, team: @team, goal_segment: segment)

    segment.destroy!

    assert_nil sequence.reload.goal_segment_id
    assert sequence.valid?
  end

  test "applies_to with a predicate filters subscribers" do
    @team.subscribers.create!(email: "in@x.com", subscribed: true)
    @team.subscribers.create!(email: "out@x.com", subscribed: false)
    segment = @team.segments.create!(
      name: "Subscribed",
      definition: {"predicate" => "subscribed = 1"}
    )

    result = segment.applies_to(@team.subscribers).pluck(:email)
    assert_equal ["in@x.com"], result
  end

  test "applies_to auto-joins companies when the predicate references companies.custom_attributes" do
    brand_co = @team.companies.create!(
      name: "Destination DC", intercom_id: "co-brand-1",
      custom_attributes: {"tenant_type" => "brand"}
    )
    creator_co = @team.companies.create!(
      name: "Creator Co", intercom_id: "co-creator-1",
      custom_attributes: {"tenant_type" => "creator"}
    )
    @team.companies.create!(
      name: "Unrelated", intercom_id: "co-other-1",
      custom_attributes: {"tenant_type" => "brand"}
    )
    sub_brand = @team.subscribers.create!(email: "brand@x.com", company: brand_co)
    @team.subscribers.create!(email: "creator@x.com", company: creator_co)
    @team.subscribers.create!(email: "lone@x.com") # no company

    segment = @team.segments.create!(
      name: "Brand contacts",
      definition: {
        "predicate" => "json_extract(companies.custom_attributes, '$.tenant_type') = 'brand'"
      }
    )

    matched = segment.applies_to(@team.subscribers).pluck(:email)
    assert_equal [sub_brand.email], matched
  end

  test "applies_to can mix subscriber and companies predicates" do
    brand_co = @team.companies.create!(
      name: "Brand", intercom_id: "co-mix-1",
      custom_attributes: {"tenant_type" => "brand"}
    )
    @team.subscribers.create!(email: "active@x.com", subscribed: true, company: brand_co)
    @team.subscribers.create!(email: "inactive@x.com", subscribed: false, company: brand_co)

    segment = @team.segments.create!(
      name: "Subscribed brand contacts",
      definition: {
        "predicate" => "subscribed = 1 AND json_extract(companies.custom_attributes, '$.tenant_type') = 'brand'"
      }
    )

    matched = segment.applies_to(@team.subscribers).pluck(:email)
    assert_equal ["active@x.com"], matched
  end

  test "applies_to keeps subscribers without a company for company rules they satisfy" do
    acme = @team.companies.create!(name: "Acme", intercom_id: "co-acme")
    @team.subscribers.create!(email: "acme@x.com", company: acme, custom_attributes: {"plan" => "free"})
    @team.subscribers.create!(email: "lone-vip@x.com", custom_attributes: {"plan" => "vip"})
    @team.subscribers.create!(email: "lone-free@x.com", custom_attributes: {"plan" => "free"})

    matching = ->(rules) {
      segment = @team.segments.create!(name: "s#{rules.hash}", rules: {"type" => "group", **rules})
      segment.applies_to(@team.subscribers).order(:id).pluck(:email)
    }
    not_acme = {"type" => "rule", "field" => "companies.name", "operator" => "not_equals", "value" => "Acme"}
    vip = {"type" => "rule", "field" => "custom_attributes.plan", "operator" => "equals", "value" => "vip"}
    at_acme = {"type" => "rule", "field" => "companies.name", "operator" => "equals", "value" => "Acme"}

    assert_equal %w[lone-vip@x.com lone-free@x.com], matching.call("combinator" => "and", "rules" => [not_acme])
    assert_equal %w[acme@x.com lone-vip@x.com], matching.call("combinator" => "or", "rules" => [vip, at_acme])
    assert_equal %w[acme@x.com], matching.call("combinator" => "and", "rules" => [at_acme])
  end

  test "validate_predicate accepts companies.<col> references" do
    errs = Segment.validate_predicate("companies.name = 'Acme'")
    assert_equal [], errs
  end

  test "validate_predicate still rejects unknown tables" do
    errs = Segment.validate_predicate("events.name = 'x'")
    assert errs.any? { |e| e.include?("disallowed table") }
  end

  test "validate_predicate allows dotted domain literals (e.g. gmail.com)" do
    errs = Segment.validate_predicate(
      "email_domain NOT IN ('gmail.com', 'yahoo.com', 'reports.acme.co.uk')"
    )
    assert_equal [], errs
  end

  test "validate_predicate still catches a disallowed table outside string literals" do
    errs = Segment.validate_predicate("email_domain != 'gmail.com' AND events.x = 1")
    assert errs.any? { |e| e.include?("disallowed table: events") }
  end

  test "applies_to raises InvalidPredicate on a forbidden token" do
    segment = @team.segments.create!(
      name: "Bad",
      definition: {"predicate" => "subscribed = 1; DROP TABLE subscribers"}
    )
    assert_raises(Segment::InvalidPredicate) do
      segment.applies_to(@team.subscribers).to_a
    end
  end

  test "validate_predicate allows created_at and updated_at columns" do
    assert_empty Segment.validate_predicate("subscribers.created_at >= datetime('now', '-1 days')")
    assert_empty Segment.validate_predicate("subscribers.updated_at < datetime('now', '-30 days')")
  end

  test "validate_predicate still rejects forbidden keywords as whole words" do
    errs = Segment.validate_predicate("1=1 OR (CREATE TABLE x (id int))")
    assert errs.any? { |e| e.include?("forbidden token: CREATE") }
    assert Segment.validate_predicate("subscribed = 1--").any? { |e| e.include?("forbidden token: --") }
  end

  def rule_tree(*rules)
    {"type" => "group", "combinator" => "and", "rules" => rules}
  end

  def plan_rule(operator, value)
    {"type" => "rule", "field" => "custom_attributes.plan", "value_type" => "string", "operator" => operator, "value" => value}
  end

  test "rules with an unfinished rule are invalid" do
    [plan_rule("in", []), plan_rule("equals", ""), plan_rule("contains", nil)].each do |empty|
      segment = @team.segments.build(name: "Unfinished", rules: rule_tree(plan_rule("equals", "vip"), empty))

      refute segment.save, "expected #{empty.inspect} to be refused"
      assert_includes segment.errors[:base], "Finish or remove the empty rule."
    end
  end

  test "rules with no rule at all are invalid" do
    segment = @team.segments.build(name: "Nothing", rules: rule_tree)

    refute segment.save
    assert_includes segment.errors[:base], "Add at least one rule."
  end

  test "rules that need no value and a false boolean stay valid" do
    segment = @team.segments.create!(name: "Set", rules: rule_tree(
      plan_rule("is_set", nil),
      {"type" => "rule", "field" => "subscribers.subscribed", "operator" => "equals", "value" => false}
    ))

    assert_equal "((json_extract(subscribers.custom_attributes, '$.plan') IS NOT NULL AND json_extract(subscribers.custom_attributes, '$.plan') != '') AND subscribers.subscribed = 0)", segment.predicate
  end

  test "a predicate-only segment stays valid when saved without rules" do
    segment = @team.segments.create!(name: "Agent made", predicate: "subscribed = 1")

    assert segment.update(name: "Renamed")
    assert segment.update(rules: "{}")
    assert_equal "subscribed = 1", segment.reload.predicate
  end

  test "validate_predicate rejects parentheses that close the caller's WHERE group" do
    assert Segment.validate_predicate("1=0) OR (subscribers.team_id = 1").any? { |e| e.include?("parentheses") }
    assert Segment.validate_predicate("subscribed = 1)").any? { |e| e.include?("parentheses") }
    assert Segment.validate_predicate("(subscribed = 1").any? { |e| e.include?("parentheses") }
    assert Segment.validate_predicate("subscribed = 'x").any? { |e| e.include?("quote") }
    # Parentheses inside string literals are data.
    assert_empty Segment.validate_predicate("(subscribers.external_id = ')(' AND (subscribed = 1))")
  end

  test "a predicate cannot escape the team or subscribed scope it is applied to" do
    other_team = create(:team)
    outsider = other_team.subscribers.create!(email: "outsider@other.test", subscribed: true)
    unsubscribed = @team.subscribers.create!(email: "left@x.com", subscribed: false)
    segment = @team.segments.create!(name: "Breakout",
      definition: {"predicate" => "1=0) OR (subscribers.id IN (#{outsider.id}, #{unsubscribed.id})"})

    assert_raises(Segment::InvalidPredicate) { segment.applies_to(@team.subscribers.subscribed).to_a }
  end

  test "a builder rule on signup date compiles and filters subscribers" do
    recent = @team.subscribers.create!(email: "recent@example.com", created_at: 2.hours.ago)
    old = @team.subscribers.create!(email: "old@example.com", created_at: 10.days.ago)
    segment = @team.segments.create!(name: "Signed up today", rules: {
      "type" => "group", "combinator" => "and",
      "rules" => [{"type" => "rule", "field" => "subscribers.created_at", "operator" => "within_last_days", "value" => 1}]
    })

    matched = segment.applies_to(@team.subscribers).to_a
    assert_includes matched, recent
    refute_includes matched, old
  end

  # ---------------------------------------------------------------------
  # PaperTrail audit-history wiring. The segment's `definition` JSON
  # carries the SQL predicate that selects who gets a campaign — versioning
  # is how we answer "what predicate ran when we sent that?".
  # ---------------------------------------------------------------------
  test "paper_trail records a version on create" do
    segment = @team.segments.create!(name: "Audit", definition: {"predicate" => "subscribed = 1"})
    assert_equal 1, segment.versions.count
    assert_equal "create", segment.versions.last.event
  end

  test "paper_trail records a version on update with the definition diff" do
    segment = @team.segments.create!(name: "Audit", definition: {"predicate" => "subscribed = 1"})
    assert_difference -> { segment.versions.count }, 1 do
      segment.update!(definition: {"predicate" => "subscribed = 1 AND id > 0"})
    end
    v = segment.versions.last
    assert_equal "update", v.event
    changes = parse_paper_trail_changes(v.object_changes)
    assert_includes changes.keys, "definition"
  end

  test "paper_trail ignores updated_at-only saves" do
    segment = @team.segments.create!(name: "Audit", definition: {"predicate" => "subscribed = 1"})
    assert_no_difference -> { segment.versions.count } do
      segment.touch
    end
  end

  test "paper_trail records a version on destroy" do
    # Segment has dependent: :restrict_with_error on campaigns — create a
    # standalone segment with no campaigns so the destroy actually runs.
    segment = @team.segments.create!(name: "Audit", definition: {"predicate" => "subscribed = 1"})
    id = segment.id
    segment.destroy!
    v = PaperTrail::Version.where(item_type: "Segment", item_id: id, event: "destroy").last
    assert_not_nil v
  end

  private

  def parse_paper_trail_changes(raw)
    return raw if raw.is_a?(Hash)
    YAML.safe_load(
      raw,
      permitted_classes: [Time, Date, DateTime, ActiveSupport::TimeWithZone, ActiveSupport::TimeZone, Symbol]
    )
  end
end
