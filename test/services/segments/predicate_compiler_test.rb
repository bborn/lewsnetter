require "test_helper"

module Segments
  class PredicateCompilerTest < ActiveSupport::TestCase
    setup do
      @team = create(:team)
    end

    # ── basic shapes ───────────────────────────────────────────────────────

    test "empty tree returns nil" do
      assert_nil PredicateCompiler.new({"type" => "group", "rules" => []}, team: @team).to_sql
    end

    test "a node that is not an object raises InvalidTree" do
      [[1], 1, {"type" => "group", "combinator" => "and", "rules" => [1]}].each do |tree|
        assert_raises(PredicateCompiler::InvalidTree) { PredicateCompiler.new(tree, team: @team).to_sql }
      end
    end

    test "single rule wraps in a group with one element" do
      sql = compile({
        "type" => "group", "combinator" => "and",
        "rules" => [
          {"type" => "rule", "field" => "subscribers.subscribed",
           "operator" => "equals", "value" => true}
        ]
      })
      assert_equal "(subscribers.subscribed = 1)", sql
    end

    test "AND combinator joins with AND" do
      sql = compile({
        "type" => "group", "combinator" => "and",
        "rules" => [
          {"type" => "rule", "field" => "subscribers.subscribed", "operator" => "equals", "value" => true},
          {"type" => "rule", "field" => "subscribers.external_id", "operator" => "contains", "value" => "@example.com"}
        ]
      })
      assert_match(/subscribers\.subscribed = 1/, sql)
      assert_match(/subscribers\.external_id LIKE '%@example\.com%'/, sql)
      assert_match(/ AND /, sql)
    end

    test "OR combinator joins with OR" do
      sql = compile({
        "type" => "group", "combinator" => "or",
        "rules" => [
          {"type" => "rule", "field" => "subscribers.subscribed", "operator" => "equals", "value" => true},
          {"type" => "rule", "field" => "subscribers.external_id", "operator" => "contains", "value" => "@foo.com"}
        ]
      })
      assert_match(/ OR /, sql)
    end

    test "nested groups compile recursively" do
      sql = compile({
        "type" => "group", "combinator" => "and",
        "rules" => [
          {"type" => "rule", "field" => "subscribers.subscribed", "operator" => "equals", "value" => true},
          {"type" => "group", "combinator" => "or", "rules" => [
            {"type" => "rule", "field" => "subscribers.external_id", "operator" => "contains", "value" => "@a.com"},
            {"type" => "rule", "field" => "subscribers.external_id", "operator" => "contains", "value" => "@b.com"}
          ]}
        ]
      })
      assert_includes sql, "subscribers.subscribed = 1"
      assert_includes sql, "subscribers.external_id LIKE '%@a.com%' ESCAPE '\\' OR subscribers.external_id LIKE '%@b.com%' ESCAPE '\\'"
      assert_match(/\(subscribers\.subscribed.*AND.*\(.*OR.*\)\)/m, sql)
    end

    # ── operator coverage ──────────────────────────────────────────────────

    test "string equals / not_equals (not_equals is NULL-permissive)" do
      assert_equal "(subscribers.external_id = 'Alice')", rule("subscribers.external_id", "equals", "Alice")
      # not_equals matches rows where the column is NULL too — consistent with
      # Intercom-style "is not Alice" semantics (a missing value trivially is
      # not Alice). Otherwise NULL rows would be silently excluded.
      assert_equal "((subscribers.external_id IS NULL OR subscribers.external_id != 'Alice'))",
        rule("subscribers.external_id", "not_equals", "Alice")
    end

    test "string starts_with / ends_with / contains / not_contains" do
      assert_includes rule("subscribers.external_id", "starts_with", "alice"), "LIKE 'alice%'"
      assert_includes rule("subscribers.external_id", "ends_with", ".com"), "LIKE '%.com'"
      assert_includes rule("subscribers.external_id", "contains", "@"), "LIKE '%@%'"
      # NULL-permissive negative: row where email is NULL passes "doesn't
      # contain @" too. The user's bug on prod: tabs_enabled not_contains
      # 'brand' should include rows where tabs_enabled is missing entirely.
      sql = rule("subscribers.external_id", "not_contains", "@")
      assert_includes sql, "subscribers.external_id IS NULL"
      assert_includes sql, "NOT LIKE '%@%'"
    end

    test "custom_attributes not_contains is NULL-permissive (the prod bug)" do
      # Regression: not_contains used to silently drop rows where the JSON
      # key was absent (NULL NOT LIKE evaluates to NULL → excluded).
      sql = rule("custom_attributes.tabs_enabled", "not_contains", "brand")
      assert_includes sql, "json_extract(subscribers.custom_attributes, '$.tabs_enabled') IS NULL"
      assert_includes sql, "NOT LIKE '%brand%'"
    end

    test "string is_set / is_not_set" do
      assert_includes rule("subscribers.external_id", "is_set", nil), "subscribers.external_id IS NOT NULL AND subscribers.external_id != ''"
      assert_includes rule("subscribers.external_id", "is_not_set", nil), "subscribers.external_id IS NULL OR subscribers.external_id = ''"
    end

    test "string in operator with multiple values" do
      sql = rule("subscribers.external_id", "in", ["a@x.com", "b@x.com", "c@x.com"])
      assert_includes sql, "subscribers.external_id IN ('a@x.com','b@x.com','c@x.com')"
    end

    # Relative windows are evaluated by SQLite at query time: the predicate
    # is stored when the segment is saved and must not freeze the window.
    test "datetime within_last_days is relative to query time" do
      sql = rule("subscribers.created_at", "within_last_days", 7)
      assert_equal "(subscribers.created_at >= datetime('now', '-7 days'))", sql
    end

    test "datetime more_than_days_ago" do
      sql = rule("subscribers.created_at", "more_than_days_ago", 30)
      assert_equal "(subscribers.created_at < datetime('now', '-30 days'))", sql
    end

    test "unix_time compares seconds against a query-time bound" do
      sql = rule("custom_attributes.last_active_at", "more_than_days_ago", 21, value_type: "unix_time")
      assert_equal "(CAST(json_extract(subscribers.custom_attributes, '$.last_active_at') AS INTEGER) < " \
        "CAST(strftime('%s', 'now', '-21 days') AS INTEGER))", sql
    end

    # A typed "010" means ten days. Integer() without a base reads a leading
    # zero as octal ("010" -> 8) and rejects "08".
    test "day counts with a leading zero are read in base ten" do
      assert_equal "(subscribers.created_at >= datetime('now', '-10 days'))",
        rule("subscribers.created_at", "within_last_days", "010")
      assert_equal "(subscribers.created_at < datetime('now', '-8 days'))",
        rule("subscribers.created_at", "more_than_days_ago", "08")
      assert_includes rule("custom_attributes.last_active_at", "within_last_days", "09", value_type: "unix_time"),
        "'-9 days'"
    end

    # Switching a rule from "before" to "in the last N days" in the builder
    # can carry the date over as the day count.
    test "a day window without a whole day count is an invalid tree" do
      ["2026-12-10T12:30", "", nil].each do |value|
        assert_raises(PredicateCompiler::InvalidTree, value.inspect) do
          rule("subscribers.created_at", "within_last_days", value)
        end
      end
      assert_raises(PredicateCompiler::InvalidTree) do
        rule("custom_attributes.last_active_at", "more_than_days_ago", "2026-12-10T12:30", value_type: "unix_time")
      end
    end

    # "-5" would compile to datetime('now', '--5 days'), which SQLite reads
    # as NULL, so the rule would silently match nobody.
    test "day counts below one are rejected" do
      ["-5", -5, "0", 0].each do |count|
        assert_raises(PredicateCompiler::InvalidTree, "count #{count.inspect}") do
          rule("subscribers.created_at", "within_last_days", count)
        end
        assert_raises(PredicateCompiler::InvalidTree, "count #{count.inspect}") do
          rule("custom_attributes.last_active_at", "more_than_days_ago", count, value_type: "unix_time")
        end
      end
    end

    test "boolean equals coerces true/false correctly" do
      assert_equal "(subscribers.subscribed = 1)", rule("subscribers.subscribed", "equals", true)
      assert_equal "(subscribers.subscribed = 0)", rule("subscribers.subscribed", "equals", false)
      assert_equal "(subscribers.subscribed = 1)", rule("subscribers.subscribed", "equals", "true")
      assert_equal "(subscribers.subscribed = 0)", rule("subscribers.subscribed", "equals", "false")
    end

    # ── number type (Intercom-style numeric comparisons) ───────────────────

    test "number equals / not_equals / less_than / greater_than" do
      assert_includes typed_rule("custom_attributes.score", :number, "equals", 42), "CAST(json_extract(subscribers.custom_attributes, '$.score') AS REAL) = 42.0"
      assert_includes typed_rule("custom_attributes.score", :number, "less_than", 10), "< 10.0"
      assert_includes typed_rule("custom_attributes.score", :number, "greater_than", 99), "> 99.0"
      # not_equals is NULL-permissive (consistent with strings).
      sql = typed_rule("custom_attributes.score", :number, "not_equals", 0)
      assert_includes sql, "IS NULL"
      assert_includes sql, "!= 0.0"
    end

    test "number between expects [lo, hi]" do
      sql = typed_rule("custom_attributes.score", :number, "between", [10, 90])
      assert_includes sql, "BETWEEN 10.0 AND 90.0"
    end

    test "number rejects non-numeric values" do
      assert_raises(PredicateCompiler::InvalidTree) do
        typed_rule("custom_attributes.score", :number, "equals", "not-a-number")
      end
    end

    # ── array type (element-wise membership) ───────────────────────────────

    test "array contains uses json_each for element matching" do
      sql = typed_rule("custom_attributes.tabs_enabled", :array, "contains", "brand")
      assert_includes sql, "EXISTS (SELECT 1 FROM json_each("
      assert_includes sql, "json_extract(subscribers.custom_attributes, '$.tabs_enabled')"
      assert_includes sql, "ELSE value END = 'brand')"
    end

    test "array not_contains is NULL-permissive + uses NOT EXISTS" do
      sql = typed_rule("custom_attributes.tabs_enabled", :array, "not_contains", "brand")
      assert_includes sql, "json_extract(subscribers.custom_attributes, '$.tabs_enabled') IS NULL"
      assert_includes sql, "NOT EXISTS"
    end

    test "array is_set treats empty array as 'not set'" do
      assert_includes typed_rule("custom_attributes.tabs_enabled", :array, "is_set", nil), "json_array_length"
      assert_includes typed_rule("custom_attributes.tabs_enabled", :array, "is_not_set", nil), "json_array_length"
    end

    # ── csv_list type (anchored substring matching) ────────────────────────

    test "csv_list contains uses anchored commas to prevent prefix collisions" do
      # The exact prod-data shape: tabs_enabled = "billing,brand_account,..."
      # Naive substring "contains brand" would match brand_account; anchored
      # matching with surrounding commas does NOT.
      sql = typed_rule("custom_attributes.tabs_enabled", :csv_list, "contains", "brand")
      assert_includes sql, "',' || COALESCE(json_extract"
      assert_includes sql, "LIKE '%,brand,%'"
    end

    test "csv_list not_contains is NULL-permissive" do
      sql = typed_rule("custom_attributes.tabs_enabled", :csv_list, "not_contains", "brand")
      assert_includes sql, "IS NULL"
      assert_includes sql, "NOT LIKE '%,brand,%'"
    end

    test "csv_list end-to-end: 'contains brand' does not match brand_account" do
      @team.subscribers.create!(email: "brand-only@example.com", external_id: "co",
        subscribed: true, custom_attributes: {"tabs_enabled" => "brand_account,reports"})
      @team.subscribers.create!(email: "real-brand@example.com", external_id: "rb",
        subscribed: true, custom_attributes: {"tabs_enabled" => "brand,reports"})

      sql = typed_rule("custom_attributes.tabs_enabled", :csv_list, "contains", "brand")
      emails = @team.subscribers.where(sql).pluck(:email)
      refute_includes emails, "brand-only@example.com"
      assert_includes emails, "real-brand@example.com"
    end

    test "csv_list end-to-end: values with an underscore match themselves" do
      @team.subscribers.create!(email: "brand-account@example.com", external_id: "ba",
        subscribed: true, custom_attributes: {"tabs_enabled" => "brand_account,reports"})
      @team.subscribers.create!(email: "reports-only@example.com", external_id: "ro",
        subscribed: true, custom_attributes: {"tabs_enabled" => "reports"})

      contains = typed_rule("custom_attributes.tabs_enabled", :csv_list, "contains", "brand_account")
      assert_empty Segment.validate_predicate(contains), "the send path re-validates stored predicates"
      assert_equal ["brand-account@example.com"], @team.subscribers.where(contains).pluck(:email)

      not_contains = typed_rule("custom_attributes.tabs_enabled", :csv_list, "not_contains", "brand_account")
      assert_equal ["reports-only@example.com"], @team.subscribers.where(not_contains).pluck(:email)
    end

    test "string LIKE operators end-to-end: _, % and \\ match literally" do
      @team.subscribers.create!(email: "annual@example.com", external_id: "pro_annual")
      @team.subscribers.create!(email: "lookalike@example.com", external_id: "proXannual")
      @team.subscribers.create!(email: "percent@example.com", external_id: "50%off")
      @team.subscribers.create!(email: "backslash@example.com", external_id: "dom\\user")

      matching = ->(op, value) { @team.subscribers.where(rule("subscribers.external_id", op, value)).order(:id).pluck(:email) }
      assert_equal ["annual@example.com"], matching.call("contains", "pro_")
      assert_equal ["annual@example.com"], matching.call("starts_with", "pro_")
      assert_equal ["annual@example.com"], matching.call("ends_with", "_annual")
      assert_equal ["percent@example.com"], matching.call("contains", "%off")
      assert_equal ["backslash@example.com"], matching.call("contains", "dom\\user")
      refute_includes matching.call("not_contains", "pro_"), "annual@example.com"
    end

    # ── custom attributes ──────────────────────────────────────────────────

    test "custom_attributes resolves via json_extract" do
      sql = rule("custom_attributes.plan", "equals", "growth")
      assert_includes sql, "CAST(json_extract(subscribers.custom_attributes, '$.plan') AS TEXT) END) = 'growth'"
    end

    test "company_attributes resolves via json_extract on companies" do
      sql = rule("company_attributes.tenant_type", "equals", "brand")
      assert_includes sql, "CAST(json_extract(companies.custom_attributes, '$.tenant_type') AS TEXT) END) = 'brand'"
    end

    test "custom_attributes with hyphen in key is allowed (safe)" do
      sql = rule("custom_attributes.acme-corp-id", "equals", "x")
      assert_includes sql, "$.acme-corp-id"
    end

    # ── security: injection attempts ───────────────────────────────────────

    test "value injection: quotes escaped in equals" do
      sql = rule("subscribers.external_id", "equals", "x' OR 1=1 --")
      # The quote should be doubled (SQLite/AR), not naively concatenated.
      refute_includes sql, "'x' OR 1=1"
      assert_includes sql, "''"  # AR escapes ' as ''
    end

    test "value injection: LIKE wildcards in contains are escaped" do
      sql = rule("subscribers.external_id", "contains", "100%off")
      # The % should be backslash-escaped so it's matched literally.
      assert_includes sql, '\\%off'
    end

    test "field whitelist rejects arbitrary SQL identifiers" do
      assert_raises(PredicateCompiler::InvalidTree) do
        rule("subscribers.password", "equals", "x")
      end
      assert_raises(PredicateCompiler::InvalidTree) do
        rule("users.password_digest", "equals", "x")
      end
    end

    test "custom_attribute key is rejected if it contains quotes or semicolons" do
      assert_raises(PredicateCompiler::InvalidTree) do
        rule("custom_attributes.foo'; DROP TABLE users; --", "equals", "x")
      end
    end

    test "unknown operator rejected for its field type" do
      assert_raises(PredicateCompiler::InvalidTree) do
        rule("subscribers.subscribed", "contains", "xyz")  # contains not valid for boolean
      end
    end

    test "unknown combinator rejected" do
      assert_raises(PredicateCompiler::InvalidTree) do
        compile({"type" => "group", "combinator" => "xor", "rules" => [
          {"type" => "rule", "field" => "subscribers.subscribed", "operator" => "equals", "value" => true}
        ]})
      end
    end

    test "unknown node type rejected" do
      assert_raises(PredicateCompiler::InvalidTree) do
        compile({"type" => "spaghetti", "rules" => []})
      end
    end

    # ── round-trip with the actual database ────────────────────────────────

    test "compiled SQL is executable against subscribers" do
      @team.subscribers.create!(email: "a@example.com", external_id: "a1", subscribed: true,
        custom_attributes: {"plan" => "pro"})
      @team.subscribers.create!(email: "b@example.com", external_id: "b1", subscribed: false,
        custom_attributes: {"plan" => "free"})

      sql = compile({
        "type" => "group", "combinator" => "and",
        "rules" => [
          {"type" => "rule", "field" => "subscribers.subscribed", "operator" => "equals", "value" => true},
          {"type" => "rule", "field" => "custom_attributes.plan", "operator" => "equals", "value" => "pro"}
        ]
      })

      result = @team.subscribers.where(sql)
      assert_equal 1, result.count
      assert_equal "a@example.com", result.first.email
    end

    test "relative windows execute against stored datetimes and unix seconds" do
      recent = @team.subscribers.create!(email: "recent@example.com", external_id: "r1", subscribed: true,
        custom_attributes: {"last_active_at" => 3.days.ago.to_i})
      stale = @team.subscribers.create!(email: "stale@example.com", external_id: "s1", subscribed: true,
        custom_attributes: {"last_active_at" => 40.days.ago.to_i})
      stale.update_columns(created_at: 40.days.ago)

      assert_equal [recent.id], @team.subscribers.where(rule("subscribers.created_at", "within_last_days", 7)).pluck(:id)
      assert_equal [stale.id], @team.subscribers.where(rule("subscribers.created_at", "more_than_days_ago", 30)).pluck(:id)
      assert_equal [recent.id], @team.subscribers.where(
        rule("custom_attributes.last_active_at", "within_last_days", 7, value_type: "unix_time")
      ).pluck(:id)
      assert_equal [stale.id], @team.subscribers.where(
        rule("custom_attributes.last_active_at", "more_than_days_ago", 21, value_type: "unix_time")
      ).pluck(:id)
    end

    test "compiled SQL with company join is executable" do
      acme = @team.companies.create!(name: "Acme", custom_attributes: {"tenant_type" => "brand"})
      widg = @team.companies.create!(name: "Widget", custom_attributes: {"tenant_type" => "agency"})
      @team.subscribers.create!(email: "a@acme.com", external_id: "a1", subscribed: true, company: acme)
      @team.subscribers.create!(email: "b@widget.com", external_id: "b1", subscribed: true, company: widg)

      sql = compile({
        "type" => "group", "combinator" => "and",
        "rules" => [
          {"type" => "rule", "field" => "company_attributes.tenant_type", "operator" => "equals", "value" => "brand"}
        ]
      })

      result = @team.subscribers.joins(:company).where(sql)
      assert_equal 1, result.count
      assert_equal "a@acme.com", result.first.email
    end

    # Round-trip: real subscribers, array-valued tabs_enabled,
    # not_contains must include the row with no tabs_enabled at all.
    test "array not_contains matches subscribers missing the key (prod bug)" do
      @team.subscribers.create!(email: "all-tabs@example.com", external_id: "a",
        subscribed: true, custom_attributes: {"tabs_enabled" => ["brand", "manager"]})
      @team.subscribers.create!(email: "manager-only@example.com", external_id: "m",
        subscribed: true, custom_attributes: {"tabs_enabled" => ["manager"]})
      @team.subscribers.create!(email: "no-attrs@example.com", external_id: "n",
        subscribed: true, custom_attributes: {})

      sql = typed_rule("custom_attributes.tabs_enabled", :array, "not_contains", "brand")
      emails = @team.subscribers.where(sql).pluck(:email)
      # The "all-tabs" row must be excluded; both manager-only and no-attrs
      # must be included.
      refute_includes emails, "all-tabs@example.com"
      assert_includes emails, "manager-only@example.com"
      assert_includes emails, "no-attrs@example.com"
    end

    # AttributeNormalizer splits "brand,manager" into an array but leaves a
    # single value like "brand" as a string, so one key holds both shapes.
    test "array rules treat a single string value as a one-item list" do
      @team.subscribers.create!(email: "list@example.com", custom_attributes: {"tabs_enabled" => ["brand", "manager"]})
      @team.subscribers.create!(email: "single@example.com", custom_attributes: {"tabs_enabled" => "brand"})
      @team.subscribers.create!(email: "other@example.com", custom_attributes: {"tabs_enabled" => "reports"})
      @team.subscribers.create!(email: "empty@example.com", custom_attributes: {"tabs_enabled" => []})
      @team.subscribers.create!(email: "none@example.com", custom_attributes: {})

      matching = ->(op, value = nil) {
        sql = typed_rule("custom_attributes.tabs_enabled", :array, op, value)
        assert_empty Segment.validate_predicate(sql), "the send path re-validates stored predicates"
        @team.subscribers.where(sql).order(:id).pluck(:email)
      }
      assert_equal %w[list@example.com single@example.com], matching.call("contains", "brand")
      assert_equal %w[other@example.com empty@example.com none@example.com], matching.call("not_contains", "brand")
      assert_equal %w[list@example.com single@example.com other@example.com], matching.call("is_set")
      assert_equal %w[empty@example.com none@example.com], matching.call("is_not_set")
    end

    # The builder offers list members as text (FieldRegistry#sample_values),
    # but an imported list can hold JSON numbers, so 7 and "7" must both
    # match the offered "7".
    test "array rules match numeric list members by the value the builder offers" do
      @team.subscribers.create!(email: "number@example.com", custom_attributes: {"product_ids" => [7, 12]})
      @team.subscribers.create!(email: "text@example.com", custom_attributes: {"product_ids" => ["7"]})
      @team.subscribers.create!(email: "padded@example.com", custom_attributes: {"product_ids" => ["07"]})
      @team.subscribers.create!(email: "decimal@example.com", custom_attributes: {"product_ids" => [2.5]})
      @team.subscribers.create!(email: "flag@example.com", custom_attributes: {"product_ids" => [true]})
      @team.subscribers.create!(email: "none@example.com", custom_attributes: {})

      offered = FieldRegistry.new(team: @team).call.values.flatten.find { |f| f[:key] == "custom_attributes.product_ids" }
      assert_equal :array, offered[:type]
      assert_includes offered[:samples], "7"

      matching = ->(op, value) {
        sql = typed_rule("custom_attributes.product_ids", :array, op, value)
        assert_empty Segment.validate_predicate(sql), "the send path re-validates stored predicates"
        @team.subscribers.where(sql).order(:id).pluck(:email)
      }
      assert_equal %w[number@example.com text@example.com], matching.call("contains", "7")
      assert_equal %w[padded@example.com decimal@example.com flag@example.com none@example.com], matching.call("not_contains", "7")
      assert_equal %w[decimal@example.com], matching.call("contains", "2.5")
      assert_empty matching.call("contains", "1"), "a true list member is not the number 1"
    end

    # The builder offers a boolean member as "true" (FieldRegistry#sample_values),
    # but json_each reports true as the integer 1 with type 'true' (#270).
    test "array rules match boolean list members by true and false" do
      @team.subscribers.create!(email: "true@example.com", custom_attributes: {"flags" => [true]})
      @team.subscribers.create!(email: "false@example.com", custom_attributes: {"flags" => [false]})
      @team.subscribers.create!(email: "text@example.com", custom_attributes: {"flags" => ["true"]})
      @team.subscribers.create!(email: "one@example.com", custom_attributes: {"flags" => [1]})

      matching = ->(op, value) {
        sql = typed_rule("custom_attributes.flags", :array, op, value)
        assert_empty Segment.validate_predicate(sql), "the send path re-validates stored predicates"
        @team.subscribers.where(sql).order(:id).pluck(:email)
      }
      assert_equal %w[true@example.com text@example.com], matching.call("contains", "true")
      assert_equal %w[false@example.com], matching.call("contains", "false")
      assert_equal %w[false@example.com one@example.com], matching.call("not_contains", "true")
      assert_equal %w[one@example.com], matching.call("contains", "1")
    end

    # An imported CSV stores "12" and the API stores 12 under the same key. The
    # builder offers both as "12", so text rules must treat them alike.
    test "text rules match numbers and booleans by the value the builder offers" do
      {"text" => "12", "integer" => 12, "decimal" => 12.5, "true" => true, "true-text" => "true", "false" => false, "one" => 1}.each do |name, value|
        @team.subscribers.create!(email: "#{name}@example.com", custom_attributes: {"seats" => value})
      end
      @team.subscribers.create!(email: "none@example.com", custom_attributes: {})

      offered = FieldRegistry.new(team: @team).call.values.flatten.find { |f| f[:key] == "custom_attributes.seats" }
      assert_equal :string, offered[:type]
      assert_equal %w[1 12 12.5 false true], offered[:samples]

      matching = ->(op, value = nil) {
        sql = typed_rule("custom_attributes.seats", :string, op, value)
        assert_empty Segment.validate_predicate(sql), "the send path re-validates stored predicates"
        @team.subscribers.where(sql).order(:id).pluck(:email).map { |email| email.delete_suffix("@example.com") }
      }
      assert_equal %w[text integer], matching.call("equals", "12")
      assert_equal %w[decimal], matching.call("equals", "12.5")
      assert_equal %w[true true-text], matching.call("equals", "true")
      assert_equal %w[one], matching.call("equals", "1")
      assert_equal %w[decimal true true-text false one none], matching.call("not_equals", "12")
      assert_equal %w[text integer decimal false one none], matching.call("not_equals", "true")
      assert_equal %w[text integer false], matching.call("in", %w[12 false])
      assert_equal %w[true true-text], matching.call("contains", "ru")
      assert_equal %w[text integer decimal one none], matching.call("not_contains", "e")
      assert_equal %w[true true-text], matching.call("starts_with", "tr")
      assert_equal %w[true true-text false], matching.call("ends_with", "e")
      assert_equal %w[none], matching.call("is_not_set")
    end

    test "company text rules match numbers and booleans by their text" do
      {"text" => "12", "integer" => 12, "true" => true}.each do |name, value|
        company = @team.companies.create!(name: name, custom_attributes: {"tier" => value})
        @team.subscribers.create!(email: "#{name}@example.com", company: company)
      end

      matching = ->(op, value) {
        sql = typed_rule("company_attributes.tier", :string, op, value)
        assert_empty Segment.validate_predicate(sql), "the send path re-validates stored predicates"
        @team.subscribers.joins(:company).where(sql).order(:id).pluck(:email)
      }
      assert_equal %w[text@example.com integer@example.com], matching.call("equals", "12")
      assert_equal %w[true@example.com], matching.call("not_equals", "12")
      assert_equal %w[true@example.com], matching.call("equals", "true")
    end

    private

    def compile(tree)
      PredicateCompiler.new(tree, team: @team).to_sql
    end

    # Convenience for single-rule cases.
    def rule(field, operator, value, value_type: nil)
      node = {"type" => "rule", "field" => field, "operator" => operator, "value" => value}
      node["value_type"] = value_type if value_type
      compile({"type" => "group", "combinator" => "and", "rules" => [node]})
    end

    # Same as `rule`, plus a value_type hint (required for non-string custom
    # attributes — without it the compiler defaults to :string).
    def typed_rule(field, value_type, operator, value)
      compile({
        "type" => "group", "combinator" => "and",
        "rules" => [{"type" => "rule", "field" => field, "value_type" => value_type.to_s,
                     "operator" => operator, "value" => value}]
      })
    end
  end
end
