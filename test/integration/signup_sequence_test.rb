require "test_helper"
require "support/signup_forms"

# A form that starts a sequence.
class SignupSequenceTest < ActionDispatch::IntegrationTest
  include SignupForms

  setup do
    @team.update!(sequences_enabled: true)
    @sequence = sequence
    create(:sequence_step, sequence: @sequence, delay_minutes: 0)
    @form.update!(sequence: @sequence)
  end

  def sequence(team: @team, sender: @sender, **more)
    create(:sequence, team: team, name: "Welcome notes", trigger_type: "form", trigger_event_name: nil, status: "active", sender_address: sender, **more)
  end

  def join(email)
    sign_up(email)
    confirm(last_signup)
    @team.subscribers.with_email(email).first
  end

  test "it starts when somebody confirms, once, and not before" do
    sign_up "new@list.example"
    assert_empty @sequence.enrollments
    signup = last_signup
    2.times { confirm(signup) }
    assert_equal [signup.reload.subscriber], @sequence.enrollments.map(&:subscriber)

    travel 1.hour
    join "new@list.example"
    assert_equal 1, @sequence.enrollments.count, "once each, as the sequence says"
  end

  test "somebody who was on the list already gets it too, within the sequence's own rules" do
    create(:subscriber, team: @team, email: "old@list.example")
    out = create(:subscriber, team: @team, email: "out@list.example", tags: ["customer"])
    @sequence.update!(exit_segment: create(:segment, team: @team, definition: {"predicate" => "EXISTS (SELECT 1 FROM json_each(subscribers.tags) WHERE value = 'customer')"}))
    join "old@list.example"
    join "out@list.example"
    assert_equal ["old@list.example"], @sequence.enrollments.map { it.subscriber.email }
    assert_includes out.reload.tags, "from-form"
  end

  test "somebody we may not email doesn't get it" do
    sign_up "gone@list.example"
    Suppression.suppress(team: @team, email: "gone@list.example", reason: "manual")
    confirm(last_signup)
    assert_response :gone
    assert_empty @sequence.enrollments
  end

  test "a sequence that is off doesn't stop the sign-up, and the owner sees it" do
    ["The sequence \"Welcome notes\" isn't on.", "Sequences are turned off for your team, so \"Welcome notes\" won't start."].each_with_index do |problem, n|
      n.zero? ? @sequence.update!(status: "paused") : [@sequence.update!(status: "active"), @team.update!(sequences_enabled: false)]
      @form = SignupForm.find(@form.id)
      assert_equal [problem], @form.publish_problems
      assert join("p#{n}@list.example").subscribed
      assert_empty @sequence.enrollments
    end
    @form.close!
    assert_raises(ActiveRecord::RecordInvalid) { @form.publish! }
  end

  test "a sequence that fails to start doesn't keep them off the list" do
    @sequence.update!(exit_segment: create(:segment, team: @team, definition: {"predicate" => "abs(-9223372036854775807 - 1) = 1"}))
    sign_up "new@list.example"
    confirm(last_signup)
    assert_response :see_other
    assert_equal "confirmed", last_signup.state
    assert @team.subscribers.with_email("new@list.example").first.subscribed
    assert_empty @sequence.enrollments
  end

  test "a form without one, and one whose sequence was deleted, go on" do
    @sequence.reload.destroy!
    assert_nil @form.reload.sequence_id
    assert_empty @form.publish_problems
    assert join("new@list.example")
  end

  test "only the team's own sequences for forms can be picked" do
    theirs = sequence(team: create(:team, sequences_enabled: true), sender: nil, status: "draft")
    theirs.update!(name: "Hidden plans")
    by_event = create(:sequence, team: @team)
    sign_in @user
    edit = "/account/signup_forms/#{@form.to_param}"
    post "#{edit}/preview", params: {signup_form: {sequence_id: theirs.id}}
    assert_response :not_found
    sign_in @user
    patch edit, params: {signup_form: {sequence_id: theirs.id}}
    assert_response :not_found
    sign_in @user
    patch edit, params: {signup_form: {sequence_id: by_event.id}}
    assert_response :unprocessable_content

    tool = ->(id) { Mcp::Tools::SignupForms::Update.new.call(arguments: {"id" => @form.id, "sequence_id" => id}, context: Mcp::Tool::Context.new(user: @user, team: @team)) }
    error = assert_raises(ActiveRecord::RecordInvalid) { tool.call(theirs.id) }
    assert_no_match(/Hidden/, error.message)
    assert_equal @sequence, @form.reload.sequence
    assert_nil tool.call(nil).dig(:signup_form, :sequence_id)
  end

  test "a sequence that a form starts can't get another trigger" do
    assert_not @sequence.reload.update(trigger_type: "event", trigger_event_name: "signed_up")
    assert_includes @sequence.errors.full_messages.to_sentence, "Sunday notes"
    @form.update!(sequence: nil)
    assert @sequence.reload.update(trigger_type: "event", trigger_event_name: "signed_up")
  end

  test "the owner's pages" do
    sign_in @user
    get "/account/signup_forms/#{@form.to_param}/edit"
    assert_select "select[name='signup_form[sequence_id]'] option[selected]", "Welcome notes"
    assert_includes response.body, "The sequence &quot;Welcome notes&quot; is on"
    get "/account/teams/#{@team.to_param}/sequences"
    assert_includes response.body, "Sunday notes"
    get "/account/teams/#{@team.to_param}/sequences/new?trigger=form"
    assert_select "select[name='sequence[trigger_type]'] option[selected]", "Signs up with a form"

    @form.update!(sequence: nil)
    @team.update!(sequences_enabled: false)
    get "/account/signup_forms/#{@form.to_param}/edit"
    assert_select "select[name='signup_form[sequence_id]']", 0
  end

  test "changing the sequence with a tool asks first" do
    tool = Mcp::Tools::SignupForms::Update
    context = Mcp::Tool::Context.new(user: @user, team: @team)
    assert tool.requires_approval?({"id" => @form.id, "sequence_id" => @sequence.id})
    assert_includes tool.new.approval_summary(arguments: {"id" => @form.id, "sequence_id" => @sequence.id}, context: context), "Welcome notes"
  end
end
