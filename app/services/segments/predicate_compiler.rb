# frozen_string_literal: true

module Segments
  # Compiles a UI-built rule tree into a safe SQL WHERE fragment for the
  # `subscribers` table (with `companies` auto-joined when referenced).
  #
  # Tree shape (parsed from JSON in the segment definition):
  #
  #   {
  #     "type": "group",
  #     "combinator": "and",            # "and" | "or"
  #     "rules": [
  #       {"type": "rule", "field": "subscribers.subscribed",
  #        "operator": "equals", "value": true},
  #       {"type": "group", "combinator": "or", "rules": [...]}
  #     ]
  #   }
  #
  # Security model:
  # - Field names are looked up in a whitelist (FIELDS) — anything else is
  #   rejected. Custom attributes are namespaced under "custom_attributes."
  #   and "company_attributes." and rendered through json_extract with the
  #   key inside ' single quotes (validated to be word-char only).
  # - Values are interpolated via ActiveRecord::Base.sanitize_sql_array so
  #   we never concatenate user strings into SQL directly.
  # - Operators are also enumerated; unknown ops raise.
  #
  # NULL semantics for negative operators:
  #   "not_contains", "not_equals", "array_not_contains" are NULL-permissive
  #   (they include rows where the column is NULL / the JSON key is absent).
  #   This matches Intercom / most segmentation tools: an attribute that
  #   doesn't exist trivially "doesn't contain" or "doesn't equal" any value.
  #
  # Returns nil when the tree compiles to no rules (so the caller can fall
  # through to "match everything" semantics or treat as empty as needed).
  class PredicateCompiler
    class InvalidTree < StandardError; end

    # Field metadata: SQL expression + value type + label (for the UI).
    # Built-in fields. Custom attributes resolved separately.
    # `subscribers.email` and `subscribers.name` are intentionally excluded —
    # both are encrypted at rest (ActiveRecord Encryption), so column-level
    # SQL predicates compare against ciphertext and never match. If we ever
    # need email-based segmentation we'll add `email` back via the
    # deterministic-encryption transformer (Rails encrypts the input, then
    # compares ciphertext-to-ciphertext) — for now external_id covers the
    # "this specific person" lookup.
    FIELDS = {
      "subscribers.external_id" => {sql: "subscribers.external_id", type: :string, label: "External ID"},
      "subscribers.subscribed" => {sql: "subscribers.subscribed", type: :boolean, label: "Subscribed"},
      "subscribers.unsubscribed_at" => {sql: "subscribers.unsubscribed_at", type: :datetime, label: "Unsubscribed at"},
      "subscribers.bounced_at" => {sql: "subscribers.bounced_at", type: :datetime, label: "Bounced at"},
      "subscribers.complained_at" => {sql: "subscribers.complained_at", type: :datetime, label: "Complained at"},
      "subscribers.created_at" => {sql: "subscribers.created_at", type: :datetime, label: "Created at"},
      "subscribers.updated_at" => {sql: "subscribers.updated_at", type: :datetime, label: "Updated at"},
      "subscribers.last_contacted_at" => {sql: "subscribers.last_contacted_at", type: :datetime, label: "Last contacted"},
      "subscribers.times_contacted" => {sql: "COALESCE(subscribers.times_contacted, 0)", type: :number, label: "Times contacted"},
      # Set by sequence step actions (Subscriber#add_tag!), never by the sync.
      "subscribers.tags" => {sql: "subscribers.tags", type: :array, label: "Tags"},
      "companies.name" => {sql: "companies.name", type: :string, label: "Company name"},
      "companies.external_id" => {sql: "companies.external_id", type: :string, label: "Company external ID"}
    }.freeze

    # Per-type operator catalog. Each operator declares the SQL form and
    # whether it expects a value (some, like is_set, do not).
    OPERATORS = {
      string: %w[equals not_equals contains not_contains starts_with ends_with is_set is_not_set in],
      boolean: %w[equals],
      datetime: %w[before after within_last_days more_than_days_ago is_set is_not_set],
      # Unix seconds stored as a number (e.g. the source app's last_active_at).
      unix_time: %w[within_last_days more_than_days_ago is_set is_not_set],
      number: %w[equals not_equals less_than greater_than less_than_or_equal greater_than_or_equal between is_set is_not_set],
      array: %w[contains not_contains is_set is_not_set],
      # csv_list is for comma-separated string values like
      # "billing,brand_account,influencer_hub". Anchored matching prevents
      # "brand" from accidentally matching "brand_account".
      csv_list: %w[contains not_contains is_set is_not_set]
    }.freeze

    SAFE_KEY = /\A[A-Za-z0-9_-]+\z/

    def initialize(tree, team:)
      @tree = tree.is_a?(String) ? JSON.parse(tree) : tree
      @team = team
    end

    # Returns the WHERE-fragment string, or nil if the tree resolves to
    # no constraints (caller decides what that means).
    def to_sql
      compile_node(@tree)
    end

    private

    def compile_node(node)
      return nil if node.nil?
      raise InvalidTree, "expected a rule or group object, got #{node.class}" unless node.is_a?(Hash)
      case node["type"]
      when "group" then compile_group(node)
      when "rule" then compile_rule(node)
      else raise InvalidTree, "unknown node type: #{node["type"].inspect}"
      end
    end

    def compile_group(group)
      combinator = (group["combinator"] || "and").to_s.downcase
      raise InvalidTree, "bad combinator #{combinator.inspect}" unless %w[and or].include?(combinator)

      parts = Array(group["rules"]).map { |child| compile_node(child) }.compact.reject(&:empty?)
      return nil if parts.empty?
      "(#{parts.join(" #{combinator.upcase} ")})"
    end

    def compile_rule(rule)
      sql_field, value_type = resolve_field(rule["field"], rule["value_type"])
      operator = rule["operator"].to_s
      unless OPERATORS.fetch(value_type, []).include?(operator)
        raise InvalidTree, "operator #{operator.inspect} not allowed for #{value_type} field"
      end
      compile_op(sql_field, value_type, operator, rule["value"])
    end

    # Resolves a field key to a (sql_expression, value_type) pair.
    # Built-in fields are looked up in FIELDS. Custom-attribute keys are
    # validated for safety and rendered via json_extract. The optional
    # `hint` arg lets the caller force a value-type for custom attributes
    # (the UI sends this based on observed data so the same key can be
    # filtered as :number, :array, or :string depending on what we saw).
    def resolve_field(key, hint = nil)
      return [FIELDS[key][:sql], FIELDS[key][:type]] if FIELDS.key?(key)

      if (m = key.to_s.match(/\Acustom_attributes\.([\w-]+)\z/))
        attr_key = m[1]
        raise InvalidTree, "unsafe custom attribute key" unless attr_key.match?(SAFE_KEY)
        [%(json_extract(subscribers.custom_attributes, '$.#{attr_key}')), coerce_type(hint)]
      elsif (m = key.to_s.match(/\Acompany_attributes\.([\w-]+)\z/))
        attr_key = m[1]
        raise InvalidTree, "unsafe company attribute key" unless attr_key.match?(SAFE_KEY)
        [%(json_extract(companies.custom_attributes, '$.#{attr_key}')), coerce_type(hint)]
      else
        raise InvalidTree, "field #{key.inspect} is not whitelisted"
      end
    end

    def coerce_type(hint)
      sym = hint.to_s.to_sym
      OPERATORS.key?(sym) ? sym : :string
    end

    # rubocop:disable Metrics/CyclomaticComplexity, Metrics/MethodLength
    def compile_op(field, type, op, raw_value)
      case [type, op]
      # ── string ───────────────────────────────────────────────────────────
      when [:string, "equals"]
        sanitize("#{as_text(field)} = ?", raw_value.to_s)
      when [:string, "not_equals"]
        # NULL-permissive: rows where the column is NULL also "don't equal" X.
        sanitize("(#{field} IS NULL OR #{as_text(field)} != ?)", raw_value.to_s)
      when [:string, "contains"]
        sanitize("#{as_text(field)} LIKE ? ESCAPE '\\'", "%#{escape_like(raw_value.to_s)}%")
      when [:string, "not_contains"]
        # NULL-permissive — a missing JSON key trivially doesn't contain X.
        sanitize("(#{field} IS NULL OR #{as_text(field)} NOT LIKE ? ESCAPE '\\')", "%#{escape_like(raw_value.to_s)}%")
      when [:string, "starts_with"]
        sanitize("#{as_text(field)} LIKE ? ESCAPE '\\'", "#{escape_like(raw_value.to_s)}%")
      when [:string, "ends_with"]
        sanitize("#{as_text(field)} LIKE ? ESCAPE '\\'", "%#{escape_like(raw_value.to_s)}")
      when [:string, "is_set"]
        "(#{field} IS NOT NULL AND #{field} != '')"
      when [:string, "is_not_set"]
        "(#{field} IS NULL OR #{field} = '')"
      when [:string, "in"]
        values = Array(raw_value).reject(&:blank?).map(&:to_s)
        return nil if values.empty?
        sanitize("#{as_text(field)} IN (?)", values)

      # ── boolean ──────────────────────────────────────────────────────────
      when [:boolean, "equals"]
        truthy = ActiveModel::Type::Boolean.new.cast(raw_value)
        # SQLite stores booleans as integers.
        "#{field} = #{truthy ? 1 : 0}"

      # ── datetime ─────────────────────────────────────────────────────────
      when [:datetime, "before"]
        sanitize("#{field} < ?", parse_time(raw_value))
      when [:datetime, "after"]
        sanitize("#{field} > ?", parse_time(raw_value))
      # Relative bounds are computed by SQLite at query time. The predicate is
      # compiled once, when the segment is saved, so a Ruby `7.days.ago` here
      # would freeze "the last 7 days" to the week the segment was created.
      when [:datetime, "within_last_days"]
        "#{field} >= #{sql_days_ago(raw_value)}"
      when [:datetime, "more_than_days_ago"]
        "#{field} < #{sql_days_ago(raw_value)}"
      when [:datetime, "is_set"]
        "#{field} IS NOT NULL"
      when [:datetime, "is_not_set"]
        "#{field} IS NULL"

      # ── unix_time (seconds since the epoch) ──────────────────────────────
      when [:unix_time, "within_last_days"]
        "CAST(#{field} AS INTEGER) >= #{sql_unix_days_ago(raw_value)}"
      when [:unix_time, "more_than_days_ago"]
        "CAST(#{field} AS INTEGER) < #{sql_unix_days_ago(raw_value)}"
      when [:unix_time, "is_set"]
        "#{field} IS NOT NULL"
      when [:unix_time, "is_not_set"]
        "#{field} IS NULL"

      # ── number ───────────────────────────────────────────────────────────
      when [:number, "equals"]
        sanitize("CAST(#{field} AS REAL) = ?", parse_number(raw_value))
      when [:number, "not_equals"]
        sanitize("(#{field} IS NULL OR CAST(#{field} AS REAL) != ?)", parse_number(raw_value))
      when [:number, "less_than"]
        sanitize("CAST(#{field} AS REAL) < ?", parse_number(raw_value))
      when [:number, "greater_than"]
        sanitize("CAST(#{field} AS REAL) > ?", parse_number(raw_value))
      when [:number, "less_than_or_equal"]
        sanitize("CAST(#{field} AS REAL) <= ?", parse_number(raw_value))
      when [:number, "greater_than_or_equal"]
        sanitize("CAST(#{field} AS REAL) >= ?", parse_number(raw_value))
      when [:number, "between"]
        lo, hi = Array(raw_value).first(2).map { |v| parse_number(v) }
        raise InvalidTree, "between needs two values" unless lo && hi
        sanitize("CAST(#{field} AS REAL) BETWEEN ? AND ?", lo, hi)
      when [:number, "is_set"]
        "#{field} IS NOT NULL"
      when [:number, "is_not_set"]
        "#{field} IS NULL"

      # ── csv_list (anchored substring on comma-separated strings) ─────────
      # Wraps the field in commas before matching so "brand" can't match
      # "brand_account". NULL-permissive on not_contains.
      when [:csv_list, "contains"]
        sanitize(
          "(',' || COALESCE(#{field}, '') || ',') LIKE ? ESCAPE '\\'",
          "%,#{escape_like(raw_value.to_s)},%"
        )
      when [:csv_list, "not_contains"]
        sanitize(
          "(#{field} IS NULL OR (',' || #{field} || ',') NOT LIKE ? ESCAPE '\\')",
          "%,#{escape_like(raw_value.to_s)},%"
        )
      when [:csv_list, "is_set"]
        "(#{field} IS NOT NULL AND #{field} != '')"
      when [:csv_list, "is_not_set"]
        "(#{field} IS NULL OR #{field} = '')"

      # ── array (element-wise via json_each) ───────────────────────────────
      when [:array, "contains"]
        sanitize(
          "EXISTS (SELECT 1 FROM json_each(#{as_json_array(field)}) WHERE #{JSON_EACH_TEXT_VALUE} = ?)",
          raw_value.to_s
        )
      when [:array, "not_contains"]
        # NULL-permissive — a missing array trivially doesn't contain X.
        sanitize(
          "(#{field} IS NULL OR NOT EXISTS (SELECT 1 FROM json_each(#{as_json_array(field)}) WHERE #{JSON_EACH_TEXT_VALUE} = ?))",
          raw_value.to_s
        )
      when [:array, "is_set"]
        # An "empty array" counts as not set, consistent with Intercom.
        "(#{field} IS NOT NULL AND json_array_length(#{as_json_array(field)}) > 0)"
      when [:array, "is_not_set"]
        "(#{field} IS NULL OR json_array_length(#{as_json_array(field)}) = 0)"

      else
        raise InvalidTree, "unhandled (#{type}, #{op}) combo"
      end
    end
    # rubocop:enable Metrics/CyclomaticComplexity, Metrics/MethodLength

    # The builder offers every value of a text attribute as text, but
    # json_extract returns a stored number as a number and a boolean as 1 or
    # 0, and SQLite never finds the integer 12 equal to the text '12'. Read a
    # number by its text and a boolean as 'true' or 'false', like
    # JSON_EACH_TEXT_VALUE does for list members. Columns are text already.
    def as_text(field)
      return field unless field.start_with?("json_extract(")
      type = field.sub("json_extract", "json_type")
      "(CASE WHEN #{type} IN ('true', 'false') THEN #{type} ELSE CAST(#{field} AS TEXT) END)"
    end

    # json_extract returns a stored array as JSON text but a stored string
    # as bare text, which json_each and json_array_length reject as
    # malformed JSON. AttributeNormalizer leaves a single list value
    # ("brand", no comma) as a string, so treat any non-array value as a
    # one-item list.
    def as_json_array(field)
      "(CASE WHEN json_valid(#{field}) AND json_type(#{field}) = 'array' " \
        "THEN #{field} ELSE json_array(#{field}) END)"
    end

    # The builder offers list members as text, but an imported list can hold
    # JSON numbers, and SQLite never finds the integer 7 equal to the text
    # '7'. Compare numbers by their text. json_each reports a boolean as 1 or
    # 0 with type 'true' or 'false', so compare a boolean by its type name:
    # true matches "true" and never "1". Text and nulls stay as they are.
    JSON_EACH_TEXT_VALUE = "CASE WHEN type IN ('integer', 'real') THEN CAST(value AS TEXT) " \
      "WHEN type IN ('true', 'false') THEN type ELSE value END"

    def sql_days_ago(raw_value)
      "datetime('now', '-#{day_count(raw_value)} days')"
    end

    def sql_unix_days_ago(raw_value)
      "CAST(strftime('%s', 'now', '-#{day_count(raw_value)} days') AS INTEGER)"
    end

    # Read a typed count in base ten: Integer("010") is octal 8 and
    # Integer("08") raises. A count below one would compile to a modifier
    # like '--5 days', which SQLite evaluates to NULL, matching nobody.
    def day_count(raw_value)
      count = raw_value.is_a?(String) ? Integer(raw_value, 10) : Integer(raw_value)
      raise InvalidTree, "day count must be at least 1, got #{raw_value.inspect}" if count < 1
      count
    rescue ArgumentError, TypeError
      raise InvalidTree, "bad day count #{raw_value.inspect}"
    end

    def sanitize(template, *args)
      ActiveRecord::Base.sanitize_sql_array([template, *args])
    end

    # Backslash-escapes LIKE wildcards. SQLite has no default LIKE escape
    # character, so every LIKE built from this must say ESCAPE '\'.
    def escape_like(str)
      str.gsub("\\", "\\\\\\\\").gsub("%", '\\%').gsub("_", '\\_')
    end

    def parse_time(value)
      return value if value.is_a?(Time) || value.is_a?(DateTime)
      Time.zone.parse(value.to_s) || raise(InvalidTree, "bad datetime #{value.inspect}")
    end

    def parse_number(value)
      Float(value)
    rescue ArgumentError, TypeError
      raise InvalidTree, "bad number #{value.inspect}"
    end
  end
end
