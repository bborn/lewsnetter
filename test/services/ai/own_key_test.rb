# frozen_string_literal: true

require "test_helper"
require "support/ai_limits"
require "support/anthropic_wire"

# A team's own Anthropic key: whose key is sent, where to, and what happens
# when it fails. The app itself runs behind Cloudflare AI Gateway here, like
# the hosted one, because that is the setup where a mistake sends our token or
# spends our money.
class AI::OwnKeyTest < ActiveSupport::TestCase
  include AILimits
  include AnthropicWire

  GATEWAY = "https://gateway.ai.cloudflare.com/v1/acct/gw/anthropic"
  APP = {"LLM_BASE_URL" => GATEWAY, "CF_AIG_TOKEN" => "cfut_app", "AI_MONTHLY_LIMIT_PER_TEAM" => "2"}.freeze
  OPTIONS = %i[anthropic_api_key anthropic_api_base default_model request_timeout context_budget].freeze

  setup do
    @current = Llm::Configuration.singleton_class.instance_method(:current)
    @headers = RubyLLM::Providers::Anthropic.instance_method(:headers)
    @saved = OPTIONS.index_with { |option| RubyLLM.config.public_send(option) }
    @log, @logger = StringIO.new, Rails.logger
    app_runs_with(APP)
    @team, @other = create(:team), create(:team)
    @campaign = create(:campaign, team: @team, status: "sent", sent_at: 1.day.ago)
  end

  teardown do
    Llm::Configuration.singleton_class.define_method(:current, @current)
    RubyLLM::Providers::Anthropic.define_method(:headers, @headers)
    @saved.each { |option, value| RubyLLM.config.public_send(:"#{option}=", value) }
  end

  def app_runs_with(env)
    Llm::Configuration.singleton_class.define_method(:current) { Llm::Configuration.new(credentials: {}, env: env) }
    %w[cloudflare_ai_gateway ruby_llm].each { |name| load Rails.root.join("config/initializers/#{name}.rb") }
  end

  def draft_json = {subject_candidates: [{subject: "Hi", rationale: "Short"}], preheader: "p", markdown_body: "Body", suggested_send_time: "Tuesday"}.to_json

  def draft(team = @team) = AI::CampaignDrafter.new(team: team, brief: "Say hi").call

  test "the drafter and the analyst use the team's key, straight to Anthropic, without our token" do
    key = own_key(@team)
    anthropic { |request| says(request.body.to_s.include?("postmortem") ? {what_worked: "a", what_didnt: "b", what_to_try_next: "c"}.to_json : draft_json) }

    assert_equal "Body", draft.markdown_body
    assert_match "## What worked", AI::PostSendAnalyst.new(campaign: @campaign).call

    assert_equal 2, on_wire.size
    on_wire.each do |request|
      assert_equal "https://api.anthropic.com/v1/messages", request.url.to_s
      assert_equal key, request.key
      assert_empty request.headers.keys.grep(/cf-aig/i)
      assert_no_match(/cfut_app/, request.headers.to_s)
    end
  end

  test "a team without a key uses the app's gateway, and never sees another team's key" do
    key = own_key(@team)
    anthropic { says(draft_json) }
    draft
    draft(@other)

    ours = on_wire.last
    assert_equal ["#{GATEWAY}/v1/messages", "Bearer cfut_app", nil], [ours.url.to_s, ours.headers["cf-aig-authorization"], ours.key]
    assert_no_match key, ours.inspect
  end

  test "two teams at the same moment each use their own key" do
    keys = [@team, @other].index_with { |team| own_key(team) }
    @team.update!(name: "First team")
    @other.update!(name: "Second team")
    third = create(:team, name: "Third team")
    together = Concurrent::CyclicBarrier.new(3)
    anthropic do
      together.wait(5) # All three requests are open at once.
      says(draft_json)
    end

    5.times do
      [@team, @other, third].map { |team| Thread.new { Rails.application.executor.wrap { draft(Team.find(team.id)) } } }.each(&:join)
    end

    assert_equal 15, on_wire.size
    on_wire.each do |request|
      name = request.body.to_s[/(First|Second|Third) team/]
      expected = {"First team" => keys[@team], "Second team" => keys[@other]}[name]
      assert_equal expected ? [expected, "api.anthropic.com"] : [nil, "gateway.ai.cloudflare.com"], [request.key, request.host], name
    end
  end

  test "no limit, no counting, also after the key is removed again" do
    used 5
    assert_match "used this month's AI", access.refusal
    own_key(@team)
    anthropic { says(draft_json) }
    mine = access
    assert_equal [:team, true, false, nil, nil], [mine.key, mine.usable?, mine.limited?, mine.refusal, mine.notice]
    2.times { draft }

    rows = RubyLLM::ActiveRecord::Usage.order(:id).last(2)
    assert_equal [nil, nil], rows.map(&:owner)
    @team.ai_key.destroy!
    AI::Allowance.new(@team.reload).settle
    assert_equal [5_000_000], @team.ai_spends.map { |spend| spend.monthly_micros + spend.over_micros }
    assert_equal :app, access.key
  end

  test "a key that fails says so and is never tried on ours" do
    {
      refuses(401, "authentication_error", "invalid x-api-key") => ["refused", /doesn't accept your team's key.*team admin/],
      refuses(403, "permission_error", "no") => ["not_allowed", /can't use the AI model/],
      refuses(400, "invalid_request_error", "Your credit balance is too low to access the Anthropic API.") => ["no_credit", /out of credit/],
      refuses(402, "billing_error", "pay") => ["no_credit", /out of credit/],
      refuses(400, "invalid_request_error", "You have reached your specified API usage limits.") => ["spending_limit", /spending limit/],
      refuses(404, "not_found_error", "model: claude-sonnet-4-6") => ["not_allowed", /can't use the AI model/],
      refuses(400, "invalid_request_error", "something else") => [nil, /couldn't handle/]
    }.each do |answer, (problem, words)|
      @team.ai_key&.destroy!
      @team = Team.find(@team.id)
      own_key(@team)
      AnthropicWire.sent.clear
      anthropic { answer }

      result = draft(Team.find(@team.id))
      assert_equal [false, "", [true]], [result.stub?, result.markdown_body, result.errors.map { |e| e.match?(words) }], answer.inspect
      assert_match words, AI::PostSendAnalyst.new(campaign: Campaign.find(@campaign.id)).call
      assert_equal ["api.anthropic.com"], on_wire.map(&:host).uniq
      assert_equal [problem], [AI::Key.find_by(team: @team).problem], answer.inspect
    end
  end

  test "a busy Anthropic is no problem with the key, and a success clears one" do
    own_key(@team)
    RubyLLM.config.max_retries, before = 0, RubyLLM.config.max_retries
    {refuses(429, "rate_limit_error", "rate limit") => /no more requests right now/, refuses(529, "overloaded_error", "x") => /isn't answering/, refuses(500, "api_error", "x") => /isn't answering/}.each do |answer, words|
      anthropic { answer }
      assert_match words, draft(Team.find(@team.id)).errors.first
      assert_nil AI::Key.find_by(team: @team).problem
    end
    AI::Key.update_all(problem: "no_credit", problem_at: Time.current)
    anthropic { says(draft_json) }
    draft(Team.find(@team.id))
    assert_nil AI::Key.find_by(team: @team).problem
  ensure
    RubyLLM.config.max_retries = before
  end

  test "a request that is running when the key is replaced doesn't mark the new one" do
    own_key(@team)
    anthropic do
      own_key(@team, "sk-ant-api03-another-key-1234")
      refuses(401, "authentication_error", "invalid x-api-key")
    end
    draft
    assert_nil AI::Key.find_by(team: @team).problem
  end

  test "our token stays out of the team's calls when the app's address is Anthropic's own" do
    app_runs_with(APP.merge("LLM_BASE_URL" => "https://api.anthropic.com"))
    key = own_key(@team)
    anthropic { says(draft_json) }
    draft
    assert_equal ["https://api.anthropic.com/v1/messages", key], [on_wire.first.url.to_s, on_wire.first.key]
    assert_no_match(/cfut_app/, on_wire.first.headers.to_s)
  end

  # SQLite leaves a deleted row's bytes in its file, and so in new backups.
  test "a key that is removed or replaced is wiped from the database file" do
    # Long keys, and short ones after them that can't cover all of what was there.
    # Returns the first part of the encrypted key.
    stored = lambda { |length|
      own_key(@team, "sk-ant-api03-#{SecureRandom.alphanumeric(length)}")
      JSON.parse(AI::Key.connection.select_value("SELECT api_key FROM ai_keys WHERE team_id = #{@team.id}"))["p"].first(24)
    }
    in_file = ->(text) { AI::Key.connection.select_value("SELECT COUNT(*) FROM sqlite_dbpage WHERE instr(data, CAST(#{AI::Key.connection.quote(text)} AS BLOB)) > 0").positive? }

    replaced = stored.call(280)
    assert in_file.call(replaced)
    removed = stored.call(10)
    refute in_file.call(replaced)
    @team.reload.ai_key.destroy!
    refute in_file.call(removed)

    # A problem makes the row longer, so SQLite moves it past the other team's.
    noted = stored.call(280)
    own_key(@other)
    @team.reload.ai_key.failed(RubyLLM::UnauthorizedError.new(nil))
    left = stored.call(10)
    refute in_file.call(noted)
    @team.reload.destroy!
    refute in_file.call(left)
    assert_equal 0, AI::Key.connection.select_value("PRAGMA secure_delete")
  end

  test "keys saved and removed among many others leave nothing behind either" do
    teams = Array.new(40) { create(:team) }
    first_part = ->(team) { JSON.parse(AI::Key.connection.select_value("SELECT api_key FROM ai_keys WHERE team_id = #{team.id}"))["p"].first(24) }
    random = Random.new(1)
    removed = []
    160.times do |i|
      team = teams.sample(random: random)
      removed << first_part.call(team) if AI::Key.exists?(team_id: team.id)
      if i % 3 == 2
        AI::Key.find_by(team_id: team.id)&.destroy!
      else
        own_key(team, "sk-ant-api03-#{SecureRandom.alphanumeric(random.rand(10..280))}")
        AI::Key.find_by(team_id: team.id).failed(RubyLLM::UnauthorizedError.new(nil)) if i.even?
      end
    end
    pages = AI::Key.connection.select_values("SELECT data FROM sqlite_dbpage")
    assert_operator removed.size, :>, 50
    assert_empty removed.select { |text| pages.any? { |page| page.b.include?(text.b) } }
  end

  test "a saved key that can't be read stops the AI" do
    own_key(@team)
    AI::Key.connection.execute("UPDATE ai_keys SET api_key = '{\"p\":\"AAAA\",\"h\":{\"iv\":\"AAAAAAAAAAAAAAAA\",\"at\":\"AAAAAAAAAAAAAAAAAAAAAA==\"}}'")
    assert_match "can't be read", draft(Team.find(@team.id)).errors.first
    assert_empty on_wire

    anthropic { [200, {data: []}] }
    assert_nil AI::Key.save_for(@team, "sk-ant-api03-readable-again")
    assert_equal "sk-ant-api03-readable-again", AI::Key.find_by(team: @team).api_key
  end

  test "an app with no key of its own runs a team's" do
    app_runs_with({"AI_MONTHLY_LIMIT_PER_TEAM" => "0"})
    RubyLLM.config.anthropic_api_key = RubyLLM.config.anthropic_api_base = nil
    refute AI::Access.new(@other).usable?
    key = own_key(@team)
    anthropic { says(draft_json) }
    assert_equal "Body", draft.markdown_body
    chat = @team.chats.create!(user: create(:user))
    assert_equal "claude-sonnet-4-6", chat.model_id
    assert_equal [key], on_wire.map(&:key)
  end

  test "an install without a limit has no page for it, unless a key is saved" do
    app_runs_with(APP.except("AI_MONTHLY_LIMIT_PER_TEAM"))
    refute access.own_key_page?
    @team.update!(ai_monthly_limit: 3)
    assert access.own_key_page?
    @team.update!(ai_monthly_limit: nil)
    own_key(@team)
    assert access.own_key_page?
  end

  test "the key is in no log, error, dump or report" do
    key = own_key(@team)
    logger = ActiveSupport::Logger.new(@log, level: :debug)
    RubyLLM.config.logger, before = logger, RubyLLM.config.logger
    Rails.logger, rails_before = logger, Rails.logger
    # Anthropic repeating the key back is the worst case.
    anthropic { |request| refuses(401, "authentication_error", "invalid x-api-key: #{request.key}") }

    error = assert_raises(RubyLLM::UnauthorizedError) { access.then { |mine| mine.spend("x") { mine.chat.ask("Hello") } } }
    draft
    saved = AI::Key.find_by(team: @team)
    seen = [@log.string, error.message, error.full_message, saved.inspect, saved.to_json, saved.as_json.to_s, saved.serializable_hash.to_s,
      @team.reload.to_json, saved.attributes_before_type_cast.to_s, saved.context.config.inspect, AI::Key.connection.select_all("SELECT * FROM ai_keys").to_a.to_s]
    assert_match "401", @log.string
    seen.each { |text| assert_not_includes text, key }
    assert_not_includes SentryMasking.clean({"note" => "key #{key}"}).to_s, key
    assert_not_includes ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters).filter("other" => key.dup).to_s, key
  ensure
    RubyLLM.config.logger = before
    Rails.logger = rails_before
  end

  test "only AI::Access starts a chat with the model" do
    direct = Rails.root.glob("{app,lib}/**/*.{rb,rake,erb}").select { |file| file.read.match?(/RubyLLM\.(chat|embed|paint|context|moderate|transcribe)\b/) }
    assert_equal %w[app/models/ai/key.rb app/services/ai/access.rb], direct.map { |file| file.relative_path_from(Rails.root).to_s }.sort
  end
end
