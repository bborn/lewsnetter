# frozen_string_literal: true

module Segments
  # Builds the UI-side list of fields a user can pick from in the segment
  # builder: built-in subscriber/company columns + every custom_attribute key
  # the team's data has + the questions of its sign-up forms.
  #
  # Returns a hash:
  #   {
  #     "Subscriber" => [
  #       {key: "subscribers.email", label: "Email", type: :string},
  #       ...
  #     ],
  #     "Subscriber custom attributes" => [
  #       {key: "custom_attributes.plan", label: "plan", type: :string},
  #       ...
  #     ],
  #     "Company" => [...],
  #     "Company custom attributes" => [...]
  #   }
  class FieldRegistry
    # How many rows we look at first, and how many values of an attribute that
    # none of those rows have.
    SAMPLE = 200
    # SQLite functions take 1,000 arguments at most.
    REMOVED_AT_ONCE = 500
    # What the answers to a question are, when nobody has answered yet.
    QUESTION_TYPES = Hash.new(:string).merge("choose_several" => :array, "checkbox" => :boolean).freeze

    # `rules` is the segment's saved rules tree. Attributes it references that
    # no sampled row carries yet (an attribute the app hasn't sent) are still
    # listed, typed from the rule, so the builder doesn't swap them for the
    # first field in the list and rewrite the segment on save.
    def initialize(team:, rules: nil)
      @team = team
      @rules = rules
    end

    def call
      {
        "Subscriber" => builtin_subscriber_fields,
        "Subscriber custom attributes" => with_rule_fields(with_question_fields(custom_attribute_fields(:subscribers, "custom_attributes.")), "custom_attributes."),
        "Company" => builtin_company_fields,
        "Company custom attributes" => with_rule_fields(custom_attribute_fields(:companies, "company_attributes."), "company_attributes.")
      }.reject { |_, fields| fields.blank? }
    end

    # Operator catalog for a value type — what the UI shows in the operator
    # picker once a field is chosen. Source of truth: PredicateCompiler::OPERATORS.
    def self.operators_for(type)
      PredicateCompiler::OPERATORS[type.to_sym] || []
    end

    private

    def builtin_subscriber_fields
      PredicateCompiler::FIELDS.select { |k, _| k.start_with?("subscribers.") }.map do |key, meta|
        samples = (key == "subscribers.tags") ? tag_samples : []
        {key: key, label: meta[:label], type: meta[:type], samples: samples}
      end
    end

    def tag_samples
      @team.subscribers.where("json_array_length(subscribers.tags) > 0")
        .limit(500).pluck(:tags).flatten.uniq.sort.first(50)
    end

    def builtin_company_fields
      PredicateCompiler::FIELDS.select { |k, _| k.start_with?("companies.") }.map do |key, meta|
        {key: key, label: meta[:label], type: meta[:type], samples: []}
      end
    end

    # Every JSON key in the named table. For each key, infer the best value
    # type from observed values (array, number, boolean, or string) so the UI
    # can show the right operator catalog. The values come from a sample of the
    # rows, and for a key that none of those have, from the rows that do: after
    # an import, the newest attributes are all outside the sample.
    def custom_attribute_fields(table, key_prefix)
      rows = @team.send(table)
      sample = rows.where.not(custom_attributes: {}).limit(SAMPLE).pluck(:custom_attributes)

      # Bucket observed values by key → list of values seen.
      observed = Hash.new { |h, k| h[k] = [] }
      sample.each do |row|
        next unless row.is_a?(Hash)
        row.each { |k, v| observed[k] << v }
      end
      add_other_values(rows, observed)

      observed.keys.sort.map do |attr|
        type = infer_type(observed[attr], attr)
        {
          key: "#{key_prefix}#{attr}",
          label: attr,
          type: type,
          samples: sample_values(observed[attr], type)
        }
      end
    end

    # Adds up to SAMPLE values of each key that `observed` doesn't have yet.
    # SQLite goes through the rows once, leaves out the keys we're done with and
    # only hands over rows that have something else.
    def add_other_values(rows, observed)
      done = observed.keys
      column = "#{rows.klass.quoted_table_name}.custom_attributes"
      objects = rows.where("json_type(#{column}) = 'object'").order(:id).limit(SAMPLE)
      last_id = 0
      while last_id
        rest = without(column, done)
        found = objects.where(id: (last_id + 1)..).where("#{rest} <> '{}'").pluck(:id, Arel.sql(rest))
        found.each do |_, attrs|
          JSON.parse(attrs).each { |k, v| observed[k] << v if observed[k].size < SAMPLE }
        end
        done = observed.keys.select { |k| done.include?(k) || observed[k].size >= SAMPLE }
        last_id = (found.last.first if found.size == SAMPLE)
      end
    end

    def without(column, keys)
      keys.each_slice(REMOVED_AT_ONCE).reduce(column) do |json, slice|
        "json_remove(#{json}, #{slice.map { |k| Subscriber.connection.quote("$.#{JSON.generate(k)}") }.join(", ")})"
      end
    end

    # A question is offered before anybody answers it, and so is a choice
    # nobody has picked. What people answered decides the type.
    def with_question_fields(fields)
      fields = fields.index_by { |f| f[:label] }
      @team.signup_forms.order(:id).flat_map(&:questions).each do |question|
        field = fields[question.key] ||= {
          key: "custom_attributes.#{question.key}", label: question.key, type: QUESTION_TYPES[question.kind], samples: []
        }
        field[:samples] = question.choices | field[:samples] if %i[string array].include?(field[:type])
      end
      fields.values
    end

    def with_rule_fields(fields, key_prefix)
      known = fields.map { |f| f[:key] }
      missing = rule_leaves(@rules).select { |r| r["field"].to_s.start_with?(key_prefix) && !known.include?(r["field"]) }
      extra = missing.uniq { |r| r["field"] }.map do |r|
        type = r["value_type"].presence&.to_sym
        type = :string unless PredicateCompiler::OPERATORS.key?(type)
        {key: r["field"], label: r["field"].delete_prefix(key_prefix), type: type, samples: []}
      end
      (fields + extra).sort_by { |f| f[:label] }
    end

    def rule_leaves(node)
      return [] unless node.is_a?(Hash)
      return [node] if node["type"] == "rule"
      Array(node["rules"]).flat_map { |child| rule_leaves(child) }
    end

    # Distinct value samples for the value-input autocomplete. Skip for
    # high-cardinality / unhelpful types (datetime, number, boolean — the UI
    # has type-appropriate inputs for those). String + csv_list + array
    # surface the top values so picking is one click.
    #
    # Cardinality cap: too many distinct values means it's not categorical
    # (think email addresses or stripe_id) — autocomplete would be noise.
    MAX_DISTINCT_FOR_AUTOCOMPLETE = 50
    def sample_values(values, type)
      return [] unless %i[string csv_list array].include?(type)
      flat = case type
      when :array
        values.flatten.compact.map(&:to_s)
      when :csv_list
        values.compact.flat_map { |v| v.to_s.split(",") }.map(&:strip)
      else
        values.compact.map(&:to_s)
      end
      distinct = flat.reject(&:empty?).uniq
      return [] if distinct.length > MAX_DISTINCT_FOR_AUTOCOMPLETE
      distinct.sort
    end

    # Best-effort: if any observed value is an array → :array (it dominates).
    # Then check uniform booleans / numbers; if observed strings all look
    # like CSVs (comma-separated, no spaces around commas, more than one
    # segment), pick :csv_list so the UI surfaces element-wise operators
    # that won't false-positive ("brand" matching "brand_account"). Fall
    # back to :string. Integer `*_at` keys holding epoch seconds (the source
    # app's last_active_at) are :unix_time so they get day-window operators.
    UNIX_TIME_RANGE = 946_684_800..4_102_444_800 # 2000-01-01..2100-01-01
    def infer_type(values, attr = nil)
      non_null = values.reject(&:nil?)
      return :string if non_null.empty?
      return :array if non_null.any? { |v| v.is_a?(Array) }
      return :boolean if non_null.all? { |v| v == true || v == false }
      if non_null.all? { |v| v.is_a?(Numeric) }
        unix = attr.to_s.end_with?("_at") && non_null.all? { |v| v.is_a?(Integer) && UNIX_TIME_RANGE.cover?(v) }
        return unix ? :unix_time : :number
      end
      return :csv_list if non_null.all? { |v| csv_shaped?(v) }
      :string
    end

    # A value is "CSV-shaped" if it's a string with 2+ non-empty segments
    # split on comma, and the segments don't have surrounding whitespace
    # (which would suggest natural language like "Hello, world").
    def csv_shaped?(value)
      return false unless value.is_a?(String) && value.include?(",")
      segments = value.split(",")
      return false if segments.length < 2
      segments.all? { |s| s.length.positive? && s == s.strip }
    end
  end
end
