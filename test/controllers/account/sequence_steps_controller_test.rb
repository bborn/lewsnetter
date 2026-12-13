require "test_helper"

class Account::SequenceStepsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = FactoryBot.create(:onboarded_user)
    sign_in @user
    @team = @user.current_team
    @team.update!(sequences_enabled: true)
    @sequence = FactoryBot.create(:sequence, team: @team)
  end

  test "new renders" do
    get new_account_sequence_sequence_step_url(@sequence)
    assert_response :success
    assert_select "input[name='sequence_step[subject]']"
  end

  test "create converts the delay amount + unit to minutes and builds the backing campaign" do
    assert_difference -> { @sequence.steps.count }, 1 do
      post account_sequence_sequence_steps_url(@sequence), params: {sequence_step: {
        subject: "Welcome", body_markdown: "Hello", delay_amount: "3", delay_unit: "days"
      }}
    end
    assert_redirected_to account_sequence_url(@sequence)
    step = @sequence.steps.last
    assert_equal 3 * 1440, step.delay_minutes
    assert_equal "sequence", step.campaign.status
    assert step.campaign.plain_text_only?
  end

  test "zero-padded delay amounts are decimal on create and update" do
    post account_sequence_sequence_steps_url(@sequence), params: {sequence_step: {
      subject: "Welcome", body_markdown: "Hello", delay_amount: "010", delay_unit: "days"
    }}
    assert_redirected_to account_sequence_url(@sequence)
    step = @sequence.steps.last
    assert_equal 10 * 1440, step.delay_minutes

    patch account_sequence_step_url(step), params: {sequence_step: {delay_amount: "08", delay_unit: "hours"}}
    assert_redirected_to account_sequence_url(@sequence)
    assert_equal 8 * 60, step.reload.delay_minutes
  end

  test "a delay past 100 years re-renders the form instead of raising" do
    assert_no_difference -> { @sequence.steps.count } do
      post account_sequence_sequence_steps_url(@sequence), params: {sequence_step: {
        subject: "Welcome", body_markdown: "Hello", delay_amount: "99999999999999999999", delay_unit: "days"
      }}
    end
    assert_response :unprocessable_entity
  end

  test "edit shows the delay in its largest even unit" do
    step = FactoryBot.create(:sequence_step, sequence: @sequence, delay_minutes: 120)
    get edit_account_sequence_step_url(step)
    assert_response :success
    assert_select "input[name='sequence_step[delay_amount]'][value='2']"
    assert_select "select[name='sequence_step[delay_unit]'] option[selected][value='hours']"
  end

  test "update re-renders with errors" do
    step = FactoryBot.create(:sequence_step, sequence: @sequence)
    patch account_sequence_step_url(step), params: {sequence_step: {subject: ""}}
    assert_response :unprocessable_entity
  end

  test "partial update keeps email_template and skip_segment unless explicitly cleared" do
    template = FactoryBot.create(:email_template, team: @team)
    skip_segment = @team.segments.create!(name: "Already active", definition: {"predicate" => "subscribers.subscribed = 1"})
    step = FactoryBot.create(:sequence_step, sequence: @sequence, email_template: template, skip_segment: skip_segment)

    patch account_sequence_step_url(step), params: {sequence_step: {subject: "Updated subject"}}
    assert_redirected_to account_sequence_url(@sequence)
    step.reload
    assert_equal "Updated subject", step.subject
    assert_equal template.id, step.email_template_id
    assert_equal skip_segment.id, step.skip_segment_id
    refute step.campaign.reload.plain_text_only?

    patch account_sequence_step_url(step), params: {sequence_step: {email_template_id: "", skip_segment_id: ""}}
    assert_redirected_to account_sequence_url(@sequence)
    step.reload
    assert_nil step.email_template_id
    assert_nil step.skip_segment_id
    assert step.campaign.reload.plain_text_only?
  end

  test "destroying a step pulls later enrollments back so nobody skips an email" do
    first = FactoryBot.create(:sequence_step, sequence: @sequence)
    FactoryBot.create(:sequence_step, sequence: @sequence)
    FactoryBot.create(:sequence_step, sequence: @sequence)
    at_third = @sequence.enrollments.create!(subscriber: FactoryBot.create(:subscriber, team: @team),
      state: "active", current_step: 2, next_send_at: 1.day.from_now, enrolled_at: Time.current)
    at_first = @sequence.enrollments.create!(subscriber: FactoryBot.create(:subscriber, team: @team),
      state: "active", current_step: 0, next_send_at: 1.day.from_now, enrolled_at: Time.current)

    delete account_sequence_step_url(first)
    assert_redirected_to account_sequence_url(@sequence)
    assert_equal 1, at_third.reload.current_step
    assert_equal 0, at_first.reload.current_step
    refute Campaign.exists?(first.campaign_id)
  end

  test "another team's step is not reachable" do
    other = FactoryBot.create(:sequence_step)
    get edit_account_sequence_step_url(other)
    assert_response :not_found
  end

  test "step action and sent tag save, and the step row shows them" do
    @sequence.update!(goal_event_name: "account:connected")
    post account_sequence_sequence_steps_url(@sequence), params: {sequence_step: {
      subject: "Connect", body_markdown: "Hi", delay_amount: "0", delay_unit: "days",
      sent_tag: "nudged", action_trigger: "goal", action_tag: "Connected Accts", action_exit: "1"
    }}
    step = @sequence.steps.last
    assert_equal ["goal", "Connected Accts", true, "nudged"],
      [step.action_trigger, step.action_tag, step.action_exit, step.sent_tag]

    get account_sequence_url(@sequence)
    assert_select "[data-path-step='1']", text: /tag nudged · On goal: tag Connected Accts, exit/
  end

  test "a goal action without a sequence goal re-renders with the error" do
    post account_sequence_sequence_steps_url(@sequence), params: {sequence_step: {
      subject: "Connect", body_markdown: "Hi", delay_amount: "0", delay_unit: "days",
      action_trigger: "goal", action_exit: "1"
    }}
    assert_response :unprocessable_entity
    assert_match "needs a goal on the sequence", response.body
  end
end
