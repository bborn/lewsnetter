require "test_helper"

class Account::SequencesControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = FactoryBot.create(:onboarded_user)
    sign_in @user
    @team = @user.current_team
    @team.update!(sequences_enabled: true)
    @sender = FactoryBot.create(:sender_address, team: @team, verified: true, ses_status: "verified")
  end

  # A 404 rendered from a raised exception doesn't write the session cookie,
  # so sign back in before each follow-up request.
  test "every page 404s while the team flag is off" do
    sequence = FactoryBot.create(:sequence, team: @team)
    @team.update!(sequences_enabled: false)

    get account_team_sequences_url(@team)
    assert_response :not_found
    sign_in @user
    get account_sequence_url(sequence)
    assert_response :not_found
    sign_in @user
    get new_account_sequence_sequence_step_url(sequence)
    assert_response :not_found
  end

  test "menu shows Sequences only when the flag is on" do
    get account_team_sequences_url(@team)
    assert_select "a[href=?]", account_team_sequences_path(@team)

    @team.update!(sequences_enabled: false)
    get account_team_suppressions_url(@team)
    assert_select "a[href=?]", account_team_sequences_path(@team), count: 0
  end

  test "index lists sequences with enrollment counts" do
    sequence = FactoryBot.create(:sequence, team: @team, name: "Welcome series")
    FactoryBot.create(:sequence_step, sequence: sequence)
    2.times do
      sequence.enrollments.create!(subscriber: FactoryBot.create(:subscriber, team: @team),
        state: "active", current_step: 0, next_send_at: 1.day.from_now, enrolled_at: Time.current)
    end

    get account_team_sequences_url(@team)
    assert_response :success
    assert_match "Welcome series", response.body
    assert_select "td", text: "2"
  end

  test "create, then the show page renders per-step counts" do
    assert_difference -> { @team.sequences.count }, 1 do
      post account_team_sequences_url(@team), params: {sequence: {
        name: "Trial nudges", trigger_type: "event", trigger_event_name: "trial_started",
        status: "draft", sender_address_id: @sender.id, reentry_days: ""
      }}
    end
    sequence = @team.sequences.last
    assert_redirected_to account_sequence_url(sequence)
    assert_nil sequence.reentry_days

    step = FactoryBot.create(:sequence_step, sequence: sequence, subject: "Day one")
    subscriber = FactoryBot.create(:subscriber, team: @team)
    sequence.enrollments.create!(subscriber: subscriber, state: "active", current_step: 0,
      next_send_at: Time.current, enrolled_at: Time.current)
    step.campaign.deliveries.create!(subscriber: subscriber, status: "delivered", ses_message_id: "msg-1",
      sent_at: 1.hour.ago, delivered_at: 50.minutes.ago)

    get account_sequence_url(sequence)
    assert_response :success
    assert_select "tr[data-step-position='1']" do
      assert_select "td", text: /Day one/
      assert_select "td[data-stat='waiting']", text: "1"
      assert_select "td[data-stat='sent']", text: "1"
      assert_select "td[data-stat='delivered']", text: "1"
    end
    assert_select "[data-enrollment-state='active']", text: /1/
  end

  test "create re-renders with errors" do
    post account_team_sequences_url(@team), params: {sequence: {name: "", trigger_type: "event"}}
    assert_response :unprocessable_entity
    assert_match "Name can", response.body
  end

  test "activate and pause from the show page" do
    sequence = FactoryBot.create(:sequence, team: @team, sender_address: @sender, reentry_days: 90)
    FactoryBot.create(:sequence_step, sequence: sequence)

    patch account_sequence_url(sequence), params: {sequence: {status: "active"}}
    assert_redirected_to account_sequence_url(sequence)
    assert sequence.reload.active?
    assert_equal 90, sequence.reentry_days

    patch account_sequence_url(sequence), params: {sequence: {status: "paused"}}
    assert sequence.reload.paused?
    assert_equal 90, sequence.reentry_days

    # Submitting an explicit blank clears reentry_days back to "once ever".
    patch account_sequence_url(sequence), params: {sequence: {reentry_days: ""}}
    assert_redirected_to account_sequence_url(sequence)
    assert_nil sequence.reload.reentry_days
  end

  test "activating without a sender fails" do
    sequence = FactoryBot.create(:sequence, team: @team)
    patch account_sequence_url(sequence), params: {sequence: {status: "active"}}
    assert_response :unprocessable_entity
    assert sequence.reload.draft?
  end

  test "another team's sequence is not reachable" do
    other = FactoryBot.create(:sequence)
    get account_sequence_url(other)
    assert_response :not_found
    sign_in @user
    delete account_sequence_url(other)
    assert_response :not_found
    assert Sequence.exists?(other.id)
  end

  test "destroy removes the sequence and a live sequence that excluded it can still be paused" do
    sequence = FactoryBot.create(:sequence, team: @team)
    first = FactoryBot.create(:sequence, team: @team)
    last = FactoryBot.create(:sequence, team: @team)
    survivor = FactoryBot.create(:sequence, team: @team, status: "active", sender_address: @sender,
      excluded_sequence_ids: [last.id, sequence.id, first.id])
    only_reference = FactoryBot.create(:sequence, team: @team, excluded_sequence_ids: [sequence.id])
    unrelated = FactoryBot.create(:sequence, team: @team, excluded_sequence_ids: [last.id])

    delete account_sequence_url(sequence)
    assert_redirected_to account_team_sequences_url(@team)
    refute Sequence.exists?(sequence.id)

    # What the Pause button on the show page sends.
    patch account_sequence_url(survivor), params: {sequence: {status: "paused"}}
    assert_redirected_to account_sequence_url(survivor)
    assert survivor.reload.paused?
    assert_equal [last.id, first.id], survivor.excluded_sequence_ids
    assert_empty only_reference.reload.excluded_sequence_ids
    assert_equal [last.id], unrelated.reload.excluded_sequence_ids
  end

  test "goal, exclusion and finish settings save from the form and show on the page" do
    goal = @team.segments.create!(name: "Connected", definition: {"predicate" => "subscribers.subscribed = 1"})
    other = FactoryBot.create(:sequence, team: @team, name: "Onboarding")
    sequence = FactoryBot.create(:sequence, team: @team, sender_address: @sender)

    get edit_account_sequence_url(sequence)
    assert_select "select[name='sequence[excluded_sequence_ids][]'] option[value='#{other.id}']"
    assert_select "select[name='sequence[excluded_sequence_ids][]'] option[value='#{sequence.id}']", count: 0

    patch account_sequence_url(sequence), params: {sequence: {
      goal_segment_id: goal.id, goal_event_name: "report:shared",
      excluded_sequence_ids: ["", other.id.to_s], finish_after_days: "3", completed_tag: "Didn't connect"
    }}
    assert_redirected_to account_sequence_url(sequence)
    sequence.reload
    assert_equal goal, sequence.goal_segment
    assert_equal [other.id], sequence.excluded_sequence_ids
    assert_equal 3 * 1440, sequence.finish_after_minutes

    get account_sequence_url(sequence)
    assert_select "[data-setting='goal']", text: "Connected or report:shared"
    assert_select "[data-setting='excluded']", text: "Onboarding"
    assert_select "[data-setting='finish']", text: "Wait 3 days, then tag Didn't connect"

    # Clearing the multi-select (only the hidden blank) removes the exclusion.
    patch account_sequence_url(sequence), params: {sequence: {excluded_sequence_ids: [""], goal_segment_id: ""}}
    assert_equal [], sequence.reload.excluded_sequence_ids
    assert_nil sequence.goal_segment
  end

  {
    "1e309" => "is infinite as a float",
    "1e300" => "is more minutes than the column holds",
    "36501" => "is more than 100 years",
    "three" => "is not a number"
  }.each do |days, why|
    test "a finish wait of #{days.inspect}, which #{why}, re-renders the form and keeps the saved wait" do
      sequence = FactoryBot.create(:sequence, team: @team, finish_after_minutes: 3 * 1440)

      patch account_sequence_url(sequence), params: {sequence: {finish_after_days: days}}

      assert_response :unprocessable_entity
      assert_equal 3 * 1440, sequence.reload.finish_after_minutes
    end
  end

  test "blank, fractional and long finish waits still save" do
    sequence = FactoryBot.create(:sequence, team: @team, finish_after_minutes: 3 * 1440)

    {"" => 0, "1.5" => 2160, "36500" => Sequence::MAX_WAIT_MINUTES}.each do |days, minutes|
      patch account_sequence_url(sequence), params: {sequence: {finish_after_days: days}}
      assert_redirected_to account_sequence_url(sequence)
      assert_equal minutes, sequence.reload.finish_after_minutes, days
    end
  end

  test "a sequence can be marked transactional from its form" do
    sequence = FactoryBot.create(:sequence, team: @team)
    get edit_account_sequence_url(sequence)
    assert_select "input[type=checkbox][name=?]", "sequence[transactional]"

    patch account_sequence_url(sequence), params: {sequence: {transactional: "1"}}
    assert sequence.reload.transactional?
  end
end
