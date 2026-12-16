require "application_system_test_case"

class SegmentBuilderEditTest < ApplicationSystemTestCase
  setup do
    @user = FactoryBot.create(:onboarded_user)
    @team = @user.current_team
    login_as(@user, scope: :user)
  end

  test "renaming a predicate-only segment in the form keeps its predicate" do
    # Segments made by the agent or MCP (segments_create) carry a predicate and no rules.
    segment = @team.segments.create!(name: "Paid", predicate: "json_extract(custom_attributes, '$.plan') = 'paid'")

    visit edit_account_segment_path(segment)
    assert_selector "[data-controller='segments-builder'] [data-segments-builder-target='tree'] *"
    fill_in "Name", with: "Paid customers"
    click_on "Update Segment"
    assert_text "Paid customers"

    segment.reload
    assert_equal "Paid customers", segment.name
    assert_equal "json_extract(custom_attributes, '$.plan') = 'paid'", segment.predicate
  end

  test "editing the builder on a predicate-only segment replaces the predicate with the rules" do
    segment = @team.segments.create!(name: "Paid", predicate: "json_extract(custom_attributes, '$.plan') = 'paid'")

    visit edit_account_segment_path(segment)
    find("[data-segments-builder-target='tree'] input[data-action*='changeValue']").fill_in(with: "acct_42")
    click_on "Update Segment"
    assert_text "Segment was successfully updated"

    segment.reload
    assert_equal "(subscribers.external_id = 'acct_42')", segment.predicate
  end

  test "switching a date rule to a day window clears the date before it is sent as days" do
    segment = @team.segments.create!(name: "Recent", rules: {"type" => "group", "combinator" => "and", "rules" => [
      {"type" => "rule", "field" => "subscribers.created_at", "value_type" => "datetime", "operator" => "before", "value" => "2026-12-10T12:30"}
    ]})

    visit edit_account_segment_path(segment)
    operator = find("[data-segments-builder-target='tree'] select.tomselected[data-action*='changeOperator']", visible: :all)
    # The operator select is a Tom Select; setValue fires its change event.
    page.execute_script("arguments[0].tomselect.setValue('within_last_days')", operator)
    days = find("[data-segments-builder-target='tree'] input[type='number']")

    rule = JSON.parse(find("input[name='segment[rules]']", visible: :all).value)["rules"].sole
    assert_equal ["within_last_days", ""], rule.values_at("operator", "value")

    days.fill_in(with: "10")
    click_on "Update Segment"
    assert_text "Segment was successfully updated"
    assert_equal "(subscribers.created_at >= datetime('now', '-10 days'))", segment.reload.predicate
  end
end
