require "test_helper"

module Segments
  class FieldRegistryTest < ActiveSupport::TestCase
    setup do
      @team = Team.create!(name: "Registry team")
      @team.subscribers.create!(email: "a@example.com", external_id: "a1",
        custom_attributes: {"last_active_at" => 3.days.ago.to_i, "reports_count" => 4}, tags: ["Connected Accts"])
    end

    def field(key)
      FieldRegistry.new(team: @team).call.values.flatten.find { |f| f[:key] == key }
    end

    test "integer *_at attributes holding epoch seconds are unix_time" do
      assert_equal :unix_time, field("custom_attributes.last_active_at")[:type]
      assert_equal :number, field("custom_attributes.reports_count")[:type]
      assert_includes FieldRegistry.operators_for(:unix_time), "more_than_days_ago"
    end

    test "tags are an array field sampled from subscribers" do
      tags = field("subscribers.tags")
      assert_equal :array, tags[:type]
      assert_equal ["Connected Accts"], tags[:samples]
    end

    test "attributes a saved segment uses but no subscriber has yet are still listed" do
      rules = {"type" => "group", "combinator" => "and", "rules" => [
        {"type" => "rule", "field" => "custom_attributes.tokens_count", "operator" => "equals", "value" => 0, "value_type" => "number"},
        {"type" => "group", "combinator" => "or", "rules" => [
          {"type" => "rule", "field" => "company_attributes.influencer_hub_campaigns", "operator" => "is_not_set", "value_type" => "number"}
        ]},
        {"type" => "rule", "field" => "custom_attributes.last_active_at", "operator" => "within_last_days", "value" => 3, "value_type" => "unix_time"}
      ]}
      fields = FieldRegistry.new(team: @team, rules: rules).call

      assert_equal :number, fields["Subscriber custom attributes"].find { |f| f[:key] == "custom_attributes.tokens_count" }[:type]
      assert_equal :number, fields["Company custom attributes"].find { |f| f[:key] == "company_attributes.influencer_hub_campaigns" }[:type]
      assert_equal 1, fields["Subscriber custom attributes"].count { |f| f[:key] == "custom_attributes.last_active_at" }
      assert_nil FieldRegistry.new(team: @team).call.values.flatten.find { |f| f[:key] == "custom_attributes.tokens_count" }
    end

    # More people than the builder samples, all with a name, like after an import.
    def import(attributes = {"first_name" => "Ava"}, count: CustomAttributeValues::SAMPLE + 1)
      now = Time.current
      Subscriber.insert_all!(Array.new(count) { {team_id: @team.id, email: "#{SecureRandom.hex(6)}@example.com", custom_attributes: attributes, created_at: now, updated_at: now} })
    end

    test "an attribute only people after the sample have is listed, with its own type and values" do
      import
      @team.subscribers.create!(email: "late@example.com", custom_attributes: {
        "meal" => "Dessert", "topics" => ["Baking", "Vegetarian"], "vegan" => true, "tabs_seen" => "billing,reports",
        "orders_count" => 3, "last_order_at" => 2.days.ago.to_i, "nothing" => nil
      })
      @team.subscribers.create!(email: "later@example.com", custom_attributes: {"meal" => "Dinner", "vegan" => false})

      {meal: :string, topics: :array, vegan: :boolean, tabs_seen: :csv_list, orders_count: :number, last_order_at: :unix_time, nothing: :string}.each do |name, type|
        assert_equal type, field("custom_attributes.#{name}")&.fetch(:type), name
      end
      assert_equal %w[Dessert Dinner], field("custom_attributes.meal")[:samples]
      assert_equal %w[Baking Vegetarian], field("custom_attributes.topics")[:samples]
      assert_equal %w[billing reports], field("custom_attributes.tabs_seen")[:samples]
      assert_equal ["Ava"], field("custom_attributes.first_name")[:samples]
    end

    test "a company attribute only companies after the sample have is listed" do
      now = Time.current
      Company.insert_all!(Array.new(CustomAttributeValues::SAMPLE + 1) { |i| {team_id: @team.id, name: "C#{i}", custom_attributes: {"plan" => "free"}, created_at: now, updated_at: now} })
      @team.companies.create!(name: "Late", custom_attributes: {"seats" => 12})

      assert_equal :number, field("company_attributes.seats")[:type]
      assert_equal ["free"], field("company_attributes.plan")[:samples]
    end

    test "another team's attributes aren't listed" do
      import
      Team.create!(name: "Other").subscribers.create!(email: "x@example.com", custom_attributes: {"secret" => "yes"})

      assert_nil field("custom_attributes.secret")
    end

    test "attributes that aren't a list of names and values are left out" do
      import
      import("first_name", count: 1)
      import(["first_name"], count: 1)

      assert_equal %w[first_name last_active_at reports_count], FieldRegistry.new(team: @team).call["Subscriber custom attributes"].pluck(:label)
    end

    test "it reads a limited number of values of an attribute after the sample" do
      import
      import({"meal" => "Dinner"})
      values = nil
      registry = FieldRegistry.new(team: @team)
      infer = registry.method(:infer_type)
      registry.define_singleton_method(:infer_type) do |list, name = nil|
        values = list if name == "meal"
        infer.call(list, name)
      end

      registry.call
      assert_equal CustomAttributeValues::SAMPLE, values.size
    end

    test "attributes with any name are found, however far down the list" do
      import
      import({"meal" => "Dinner", "R&D \"lab\"" => "yes", "a.b" => 1}, count: 2 * CustomAttributeValues::SAMPLE)
      @team.subscribers.create!(email: "last@example.com", custom_attributes: {"meal" => "Dessert", "R&D \"lab\"" => "no", "path\\x" => "z", "" => "blank"})

      fields = FieldRegistry.new(team: @team).call["Subscriber custom attributes"]
      assert_equal ["", "R&D \"lab\"", "a.b", "first_name", "last_active_at", "meal", "path\\x", "reports_count"], fields.pluck(:label)
    end

    test "it goes through the list once" do
      import
      import({"meal" => "Dinner"}, count: 2 * CustomAttributeValues::SAMPLE)

      # The first look, one step that fills meal, and one that finds nothing else.
      assert_queries_match(/SELECT.*custom_attributes.*FROM "subscribers"/m, count: 3) { FieldRegistry.new(team: @team).call }
    end

    test "with thousands of names it stops at 500, and still lists the questions of sign-up forms" do
      import
      import((1..3000).to_h { ["detail_#{it}", it] }, count: 1)
      import({"meal" => "Dinner"})
      @team.signup_forms.create!(name: "Blog", headline: "News", extra_fields: [{"key" => "meal", "label" => "Favorite meal?"}])

      names = FieldRegistry.new(team: @team).call["Subscriber custom attributes"].pluck(:label)
      assert_equal CustomAttributeValues::ENOUGH + 1, names.size
      assert_includes names, "meal"
      assert_includes names, "first_name"
    end

    test "thousands of names in the first rows are all listed, and nothing more is read" do
      @team.subscribers.create!(email: "many@example.com", custom_attributes: (1..3000).to_h { ["detail_#{it}", it] })
      import

      fields = nil
      assert_queries_match(/SELECT.*custom_attributes.*FROM "subscribers"/m, count: 1) { fields = FieldRegistry.new(team: @team).call }
      # And the three that the setup and import gave people.
      assert_equal 3003, fields["Subscriber custom attributes"].size
    end

    test "the questions of a sign-up form are listed before anybody answers" do
      import
      @team.signup_forms.create!(name: "Blog", headline: "News", extra_fields: [
        {"key" => "meal", "label" => "Favorite meal?", "kind" => "choose_one", "choices" => %w[Dinner Dessert]},
        {"key" => "topics", "label" => "What do you like?", "kind" => "choose_several", "choices" => %w[Vegetarian Baking]},
        {"key" => "vegan", "label" => "Vegan?", "kind" => "checkbox"},
        {"key" => "city", "label" => "Where do you live?"}
      ])

      assert_equal [:string, %w[Dinner Dessert]], field("custom_attributes.meal")&.values_at(:type, :samples)
      assert_equal [:array, %w[Vegetarian Baking]], field("custom_attributes.topics")&.values_at(:type, :samples)
      assert_equal [:boolean, []], field("custom_attributes.vegan")&.values_at(:type, :samples)
      assert_equal [:string, []], field("custom_attributes.city")&.values_at(:type, :samples)
    end

    test "a question somebody answered keeps the choices nobody picked yet" do
      @team.signup_forms.create!(name: "Blog", headline: "News", extra_fields: [
        {"key" => "meal", "label" => "Favorite meal?", "kind" => "choose_one", "choices" => %w[Dinner Dessert]}
      ])
      @team.subscribers.create!(email: "late@example.com", custom_attributes: {"meal" => "Dessert"})
      @team.subscribers.create!(email: "old@example.com", custom_attributes: {"meal" => "Brunch"})

      assert_equal %w[Dinner Dessert Brunch], field("custom_attributes.meal")[:samples]
      assert_equal 1, FieldRegistry.new(team: @team).call["Subscriber custom attributes"].count { |f| f[:label] == "meal" }
    end
  end
end
