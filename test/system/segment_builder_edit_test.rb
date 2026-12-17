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

  test "an older preview answering last doesn't replace the newer count" do
    @team.subscribers.create!(email: "new@example.com")
    @team.subscribers.create!(email: "older@example.com").update_columns(created_at: 5.days.ago)
    segment = @team.segments.create!(name: "Recent", rules: {"type" => "group", "combinator" => "and", "rules" => [
      {"type" => "rule", "field" => "subscribers.created_at", "value_type" => "datetime", "operator" => "within_last_days", "value" => "30"}
    ]})
    count = "[data-segments-builder-target='preview'] .text-6xl"

    visit edit_account_segment_path(segment)
    assert_selector count, exact_text: "2"

    # Hold each preview request until the test releases it, and mark the page
    # once the builder has read a released answer.
    page.execute_script(<<~JS)
      const realFetch = window.fetch
      const mark = (name) => document.body.insertAdjacentHTML("beforeend", `<div class="${name}" hidden></div>`)
      window.heldPreviews = []
      window.fetch = (url, options) => new Promise((resolve, reject) => {
        window.heldPreviews.push(() => realFetch(url, options).then((response) => {
          const json = response.json.bind(response)
          response.json = () => json().finally(() => setTimeout(() => mark("answered-preview")))
          resolve(response)
        }, reject))
        mark("held-preview")
      })
    JS
    days = find("[data-segments-builder-target='tree'] input[type='number']")
    type_days = ->(value) { page.execute_script("arguments[0].value = arguments[1]; arguments[0].dispatchEvent(new Event('input', {bubbles: true}))", days, value) }

    type_days.call("1")
    assert_selector ".held-preview", count: 1, visible: :all
    type_days.call("10")
    assert_selector ".held-preview", count: 2, visible: :all

    page.execute_script("window.heldPreviews[1]()")
    assert_selector count, exact_text: "2"
    page.execute_script("window.heldPreviews[0]()")
    assert_selector ".answered-preview", count: 2, visible: :all

    assert_selector count, exact_text: "2"
  end
end
