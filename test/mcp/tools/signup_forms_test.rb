# frozen_string_literal: true

require "test_helper"
require "support/signup_forms"

class Mcp::Tools::SignupFormsTest < ActiveSupport::TestCase
  include SignupForms

  Tools = Mcp::Tools::SignupForms
  ALL = [Tools::List, Tools::Get, Tools::Stats, Tools::Create, Tools::Update, Tools::SendTest, Tools::Publish, Tools::Unpublish].freeze

  setup { @ctx = Mcp::Tool::Context.new(user: @user, team: @team) }

  def run_tool(tool, **arguments) = tool.new.invoke(arguments: arguments.deep_stringify_keys, context: @ctx)

  test "from a draft to a closed form" do
    made = run_tool(Tools::Create, name: "Guides", headline: "Free guides", tags: ["guides"])[:signup_form]
    assert_equal ["draft", true], made.values_at(:status, :confirmation_required)
    assert_equal ["The form has no sender address. Choose who the confirmation email is from."], made[:to_fix_before_publishing]
    error = assert_raises(StandardError) { run_tool(Tools::Publish, id: made[:id]) }
    assert_match(/no sender address/, error.message)

    run_tool(Tools::Update, id: made[:id], sender_address_id: @sender.id, extra_fields: [{key: "city", label: "City"}])
    live = run_tool(Tools::Publish, id: made[:id])[:signup_form]
    assert_equal ["published", []], live.values_at(:status, :to_fix_before_publishing)
    assert_match %r{\Ahttps://.+/f/guides-}, live[:address]
    assert_equal %w[Guides Sunday\ notes], run_tool(Tools::List)[:signup_forms].pluck(:name)
    assert_equal "closed", run_tool(Tools::Unpublish, id: made[:id])[:signup_form][:status]
    assert_raises(Mcp::Tool::ArgumentError) { run_tool(Tools::Unpublish, id: made[:id]) }
  end

  test "questions" do
    rows = [{key: "topics", label: "Topics", kind: "choose_several", required: true, choices: %w[Roses Trees]}]
    assert_equal rows.map(&:deep_stringify_keys), run_tool(Tools::Update, id: @form.id, extra_fields: rows)[:signup_form][:extra_fields]
    [{key: "a", label: "A", kind: "file"}, {key: "a"}, {key: "a", label: "A", more: 1}].each do |bad|
      assert_raises(Mcp::Tool::ArgumentError) { run_tool(Tools::Update, id: @form.id, extra_fields: [bad]) }
    end
    error = assert_raises(ActiveRecord::RecordInvalid) { run_tool(Tools::Update, id: @form.id, extra_fields: [{key: "a", label: "A", kind: "choose_one"}]) }
    assert_includes error.message, "Question 1 (A) needs 2 to 20 choices"
  end

  test "no tool can turn the confirmation off" do
    ALL.each { assert_not_includes it.arguments_schema.to_json, "confirmation_required" }
    [[Tools::Update, {id: @form.id}], [Tools::Create, {name: "x", headline: "x"}]].each do |tool, arguments|
      assert_raises(Mcp::Tool::ArgumentError) { run_tool(tool, **arguments, confirmation_required: false) }
    end
    assert SignupForm.all.all?(&:confirmation_required)
  end

  test "no tool says who signed up or what they typed" do
    @form.signups.create!(team: @team, email: "waiting@list.example", first_name: "Zanzibarus", state: "waiting")
    assert_no_match(/waiting@|Zanzibarus/, [run_tool(Tools::List), run_tool(Tools::Get, id: @form.id), run_tool(Tools::Stats)].to_json)
  end

  test "the test email goes to the caller and its button leads nowhere" do
    result = run_tool(Tools::SendTest, id: @form.id)
    assert_equal [true, @user.email], result.values_at(:sent, :recipient_email)
    assert_equal [@user.email], @calls
    assert_equal "[TEST] Please confirm your email", @emails.sole.dig(:content, :simple, :subject, :data)
    assert_nil Signup.find_by_token_for(:confirmation, "test")
    assert_equal 0, Signup.count
    assert_raises(Mcp::Tool::ArgumentError) { run_tool(Tools::SendTest, id: @form.id, to: "a@list.example") }
  end

  test "publishing, closing, and the words and places people trust wait for a yes" do
    asks = ->(tool, **arguments) { tool.requires_approval?(arguments.deep_stringify_keys) }
    assert asks.call(Tools::Publish, id: 1)
    assert asks.call(Tools::Unpublish, id: 1)
    %i[public_name consent_line redirect_url confirmation_subject confirmation_message confirmation_button sender_address_id].each do |setting|
      assert asks.call(Tools::Update, :id => 1, setting => "x"), setting
    end
    assert_not asks.call(Tools::Update, id: 1, headline: "x")
    [Tools::List, Tools::Get, Tools::Stats, Tools::Create, Tools::SendTest].each { assert_not asks.call(it) }

    summary = Tools::Update.new.approval_summary(arguments: {"id" => @form.id, "redirect_url" => "https://x.example", "sender_address_id" => @sender.id}, context: @ctx)
    assert_includes summary, "Sunday notes"
    assert_includes summary, "https://x.example"
    assert_includes summary, @sender.email
  end

  test "the descriptions say to ask the user first" do
    [Tools::Publish, Tools::Unpublish, Tools::Update].each { assert_match(/ask the user/i, it.description) }
    ["consent line", "redirect", "sender", "wording of the confirmation email"].each { assert_includes Tools::Update.description, it }
    assert_match(/Ask the user before changing/, Tools::Update.description)
  end

  test "another team's form, a plain member and a team without the switch are refused" do
    other = create(:team).signup_forms.create!(name: "X", headline: "X")
    (ALL - [Tools::List, Tools::Create]).each do |tool|
      assert_raises(ActiveRecord::RecordNotFound) { run_tool(tool, id: other.id) }
    end
    assert_equal [@form.id], run_tool(Tools::List)[:signup_forms].pluck(:id)
    assert_raises(StandardError) { run_tool(Tools::Update, id: @form.id, sender_address_id: create(:sender_address, team: other.team).id) }

    names = -> { Chats::ToolAdapter.adapt_all(context: @ctx).map { |t| t.new.name }.grep(/signup_forms/) }
    assert_equal ALL.size, names.call.size
    @team.update!(signup_forms_enabled: false)
    assert_empty names.call
    ALL.each { |tool| assert_raises(Mcp::Tool::NotAvailable, tool.name) { run_tool(tool, id: @form.id) } }

    @team.update!(signup_forms_enabled: true)
    member = create(:user)
    create(:membership, user: member, team: @team)
    @ctx = Mcp::Tool::Context.new(user: member, team: @team)
    ALL.each { |tool| assert_raises(StandardError, tool.name) { run_tool(tool, id: @form.id, name: "x", headline: "x") } }
    assert_equal 1, @team.signup_forms.count
  end

  test "another team's sender isn't used, and nothing about it is told" do
    [true, false].product([:draft, :published]).each do |verified, state|
      theirs = create(:team).sender_addresses.create!(email: "www.hidden@other.example", name: "www.other.example", verified: verified)
      form = @team.signup_forms.create!(name: "A", headline: "B", sender_address: @sender)
      form.publish! if state == :published
      calls = {Mcp::Tools::SignupForms::Update => {"id" => form.id}, Mcp::Tools::SignupForms::Create => {"name" => "A", "headline" => "B"}}
      calls.each do |tool, arguments|
        error = assert_raises(ActiveRecord::RecordInvalid) do
          tool.new.call(arguments: {**arguments, "sender_address_id" => theirs.id}, context: Mcp::Tool::Context.new(user: @user, team: @team))
        end
        assert_match(/Sender address is invalid/, error.message)
        assert_no_match(/other\.example|hidden|verified/, error.message, "#{tool} #{state}")
      end
      assert_equal @sender, form.reload.sender_address
    end
  end
end
