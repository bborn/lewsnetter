require "test_helper"
require_relative "../../support/sequence_funnel_fixture"

# Pins the figures the show page has always printed to direct SQL counts over a
# known-shape fixture. Written first and run against the pre-redesign page, so
# any later difference between old and new figures is a deliberate, explained
# one. The same assertions run against the redesigned page in
# sequences_analytics_page_test.rb.
class Account::SequencesLegacyNumbersTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include SequenceFunnelFixture

  setup do
    @user = FactoryBot.create(:onboarded_user)
    sign_in @user
    @team = @user.current_team
    @team.update!(sequences_enabled: true)
    sender = FactoryBot.create(:sender_address, team: @team, verified: true, ses_status: "verified")
    @fx = build_funnel_fixture(@team, sender)
  end

  test "per-step cells equal direct SQL counts" do
    get account_sequence_url(@fx.sequence)
    assert_response :success
    @fx.steps.each do |step|
      expected = sql_step_counts(step)
      %i[waiting sent delivered opened clicked bounced unsubscribed skipped].each do |key|
        cell = css_select("tr[data-step-position='#{step.position}'] td[data-stat='#{key}']").first
        assert cell, "no #{key} cell for step #{step.position}"
        assert_equal expected.fetch(key), cell.text.delete(",").strip.to_i, "step #{step.position} #{key}"
      end
    end
  end

  test "enrollment state tiles equal direct SQL counts" do
    get account_sequence_url(@fx.sequence)
    expected = sql_state_counts(@fx.sequence)
    expected.each do |state, n|
      tile = css_select("[data-enrollment-state='#{state}'] .tabular-nums").first
      assert_equal n, tile.text.delete(",").strip.to_i, state
    end
  end

  test "index outcome counts equal direct SQL counts" do
    get account_team_sequences_url(@team)
    expected = sql_state_counts(@fx.sequence)
    row = css_select("tr[data-sequence-row='#{@fx.sequence.id}']").first
    cell = ->(sel) { row.css(sel).first.text.delete(",").strip.to_i }
    assert_equal 4, cell.call("td[data-stat='steps']")
    assert_equal expected.values.sum, cell.call("td[data-stat='enrolled']")
    assert_equal expected["completed"], cell.call("[data-stat='completed']")
    # The index has always merged exited + suppressed into one "left" figure.
    assert_equal expected["exited"] + expected["suppressed"], cell.call("[data-stat='exited']")
    assert_equal expected["active"], cell.call("[data-stat='active']")
  end
end
