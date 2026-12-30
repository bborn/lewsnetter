# frozen_string_literal: true

require "test_helper"
require "support/ai_limits"
require "support/anthropic_wire"

class Account::AIKeysControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include AILimits
  include AnthropicWire

  KEY = "sk-ant-api03-abcdefghijklmnop_1234-XYZ"

  setup do
    @current = Llm::Configuration.singleton_class.instance_method(:current)
    limits per_team: "2"
    @user = create(:onboarded_user)
    @team = @user.current_team
    sign_in @user
    Account::AIKeysController.cache_store.clear # The counts of the other tests.
    anthropic { [200, {data: [{id: "claude-sonnet-4-6", display_name: "Claude", type: "model"}], has_more: false}] }
  end

  teardown { Llm::Configuration.singleton_class.define_method(:current, @current) }

  def save(key) = patch(account_team_ai_path(@team), params: {ai_key: {api_key: key}})

  def teammate(team = @team)
    create(:onboarded_user).tap do |user|
      Membership.create!(user: user, team: team, user_email: user.email)
      user.update!(current_team: team)
      sign_in user
    end
  end

  test "an admin saves a key after a free check, replaces it and removes it" do
    get account_team_ai_path(@team)
    assert_select "input[type=password][name='ai_key[api_key]'][value]", false
    assert_select "[data-note=key-saved]", false

    save " #{KEY}\n"
    assert_redirected_to account_team_ai_path(@team)
    assert_equal [["GET", "https://api.anthropic.com/v1/models?limit=1", KEY]], on_wire.map { |r| ["GET", r.url.to_s, r.key] }
    assert_equal KEY, @team.reload.ai_key.api_key
    follow_redirect!
    assert_select "[data-note=key-saved]", /A key was saved on/
    assert_not_includes response.body, "sk-ant-api"

    save "#{KEY}2"
    assert_equal ["#{KEY}2", 1], [AI::Key.find_by(team: @team).api_key, AI::Key.count]

    delete account_team_ai_path(@team)
    assert_equal 0, AI::Key.count
  end

  test "the page says that a saved key can't be read, and to save it again" do
    own_key(@team)
    AI::Key.connection.execute("UPDATE ai_keys SET api_key = '{\"p\":\"AAAA\",\"h\":{\"iv\":\"AAAAAAAAAAAAAAAA\",\"at\":\"AAAAAAAAAAAAAAAAAAAAAA==\"}}'")
    get account_team_ai_path(@team)
    assert_select "[data-note=key-problem]", /can't be read\.\s+Save it again or remove it/
    assert_select "[data-note=key-saved]", false
    assert_no_match(/runs on this key/, response.body)
    assert_select "button", "Save key"
    assert_select "button", "Remove key"

    anthropic { |r| refuses(401, "authentication_error", "invalid x-api-key") }
    save KEY
    assert_select "[role=alert]", /didn't accept/
    assert_no_match(/still in use/, response.body)

    teammate
    get account_team_ai_path(@team)
    assert_select "[data-note=key-problem]", /can't be read\.\s+A team admin can save it again/

    sign_in @user
    delete account_team_ai_path(@team)
    assert_equal 0, AI::Key.count
  end

  test "a key Anthropic refuses isn't saved, isn't repeated, and leaves the old one" do
    own_key(@team, "#{KEY}old")
    anthropic { |r| refuses(401, "authentication_error", "invalid x-api-key #{r.key}") }
    save KEY
    assert_response :unprocessable_entity
    assert_select "[role=alert]", /didn't accept this key.*Your old key is still in use/m
    assert_not_includes response.body, KEY
    assert_equal "#{KEY}old", AI::Key.find_by(team: @team).api_key
  end

  test "what isn't a key is never sent" do
    {"" => /Paste/, "hello" => /doesn't look like/, "sk-ant-admin01-abcdefghijklmnop" => /admin key/, "sk-ant-api03-abc\r\nX-Evil: 1234567890" => /doesn't look like/, "sk-proj-abcdefghijklmnopqrst" => /doesn't look like/}.each do |key, words|
      save key
      assert_select "[role=alert]", words
    end
    patch account_team_ai_path(@team), params: {ai_key: {api_key: {a: 1}}}
    assert_response :unprocessable_entity
    patch account_team_ai_path(@team), params: {ai_key: "x"}
    assert_response :unprocessable_entity
    assert_empty on_wire
    assert_equal 0, AI::Key.count
  end

  test "when Anthropic doesn't answer, nothing is saved" do
    anthropic { raise Faraday::ConnectionFailed, "no route" }
    save KEY
    assert_select "[role=alert]", /couldn't be checked. Nothing was saved/
    anthropic { refuses(529, "overloaded_error", "busy") }
    save KEY
    assert_select "[role=alert]", /couldn't be checked/
    assert_equal 0, AI::Key.count
  end

  test "somebody who isn't an admin sees the page and can change nothing" do
    own_key(@team)
    teammate
    get account_team_ai_path(@team)
    assert_response :success
    assert_select "form#ai-key", false
    assert_select "button", {text: /Remove/, count: 0}
    assert_match "Only a team admin", response.body
    save KEY
    assert_response :redirect
    delete account_team_ai_path(@team)
    assert_response :redirect
    assert_equal [1, []], [AI::Key.count, on_wire]
  end

  # A page that isn't there also ends the test's session, so each gets its own.
  def not_there
    sign_in @user
    yield
    assert_response :not_found
  end

  test "another team's page is not there" do
    other = create(:team)
    own_key(other)
    not_there { get account_team_ai_path(other) }
    not_there { patch account_team_ai_path(other), params: {ai_key: {api_key: KEY}} }
    not_there { delete account_team_ai_path(other) }
    assert_equal 1, AI::Key.where(team: other).count
    assert_empty on_wire
  end

  test "without a limit there is no page and no menu item" do
    limits
    not_there { get account_team_ai_path(@team) }
    not_there { save KEY }
    assert_empty on_wire
    sign_in @user
    get account_team_campaigns_path(@team)
    assert_select "a[href='#{account_team_memberships_path(@team)}']"
    assert_select "a[href='#{account_team_ai_path(@team)}']", false
    limits per_team: "2"
    get account_team_campaigns_path(@team)
    assert_select "a[href='#{account_team_ai_path(@team)}']"
  end

  test "ten tries an hour" do
    10.times { save KEY }
    save KEY
    assert_response :too_many_requests
    assert_equal 10, on_wire.size
  end

  test "a key saved before the limit went away can still be removed" do
    own_key(@team)
    limits
    get account_team_ai_path(@team)
    assert_select "button[data-turbo-confirm='Remove the key? Your team goes back to the AI included here.']"
    delete account_team_ai_path(@team)
    assert_redirected_to account_team_path(@team)
    assert_equal 0, AI::Key.count
  end

  test "the page says what is wrong with a key" do
    own_key(@team)
    AI::Key.update_all(problem: "refused", problem_at: Time.current)
    get account_team_ai_path(@team)
    assert_select "[data-note=key-problem]", /doesn't accept your team's key.*Replace it or remove it/m
  end

  test "the key is gone with the team, and is in no log" do
    log = StringIO.new
    Rails.logger, before = ActiveSupport::Logger.new(log, level: :debug), Rails.logger
    ActiveRecord::Base.logger, records = Rails.logger, ActiveRecord::Base.logger
    ActionController::Base.logger, pages = Rails.logger, ActionController::Base.logger
    save KEY
    assert_match(/ai_keys/, log.string)
    assert_not_includes log.string, KEY
    @team.destroy!
    assert_equal 0, AI::Key.count
  ensure
    Rails.logger, ActiveRecord::Base.logger, ActionController::Base.logger = before, records, pages
  end
end
