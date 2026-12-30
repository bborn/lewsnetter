# frozen_string_literal: true

require "test_helper"
require "support/ai_limits"

module AI
  class AllowanceTest < ActiveSupport::TestCase
    include ScriptedAgent
    include AILimits

    setup do
      travel_to Time.utc(2026, 12, 10, 12)
      @team = create(:team, name: "Acme")
    end

    def allowance(now: Time.current) = Allowance.new(Team.find_by!(id: @team.id), now: now)

    # The registry in tests has no prices. The one RubyLLM ships does: $3 and $15 per million.
    def with_prices
      priced = RubyLLM::Models.models_from_bundle.find { |model| model.id == "claude-sonnet-4-6" && model.provider == "anthropic" }
      registry = Object.new.tap { |r| r.define_singleton_method(:find) { |*| priced } }
      original = RubyLLM.method(:models)
      RubyLLM.define_singleton_method(:models) { registry }
      yield
    ensure
      RubyLLM.define_singleton_method(:models, original)
    end

    def spends = @team.ai_spends.order(:id).pluck(:monthly_micros, :bought_micros, :over_micros)

    test "with a key and no limit set, nothing is limited, counted or shown" do
      used 500
      assert access.usable?
      assert_not access.limited?
      assert_nil access.refusal
      assert_nil access.notice
      assert_equal :done, access.spend("x") { :done }
      assert_empty Spend.all
    end

    test "without a key the AI is off, and a limit changes nothing" do
      Llm::Configuration.singleton_class.define_method(:current) { Llm::Configuration.new(credentials: {}, env: {"AI_MONTHLY_LIMIT_PER_TEAM" => "0"}) }
      assert_nil access.key
      assert_nil access.refusal
      assert_nil access.notice
    end

    test "the monthly amount runs out and comes back on the first" do
      limits per_team: "2"
      used 1.5
      assert_nil access.refusal
      assert_nil access.notice

      used 0.6
      assert_equal "Your team has used this month's AI. It's back on January 1.", access.refusal
      assert_equal "out", access.notice[:state]
      assert_equal [[1_500_000, 0, 0], [500_000, 0, 100_000]], spends

      travel_to Time.utc(2027, 1, 1, 0, 1)
      assert_nil access.refusal
      assert_nil access.notice
    end

    test "each call is charged once, however often it is looked at" do
      limits per_team: "2"
      used 0.5
      3.times { allowance.settle }
      assert_equal [[500_000, 0, 0]], spends
      assert_raises(ActiveRecord::RecordNotUnique) { Spend.create!(team: @team, usage_id: Spend.first.usage_id, month: Date.new(2026, 12, 1)) }
    end

    test "a call from the last minute of the month is charged to that month" do
      limits per_team: "2"
      travel_to Time.utc(2027, 1, 1, 0, 0, 5)
      used 1.9, at: Time.utc(2026, 12, 31, 23, 59, 58)
      allowance.settle
      assert_equal [Date.new(2026, 12, 1)], @team.ai_spends.pluck(:month)
      assert_nil access.notice
    end

    test "from 80% it says about how many requests are left, from the team's own average" do
      limits per_team: "2"
      used 1.59
      allowance.settle
      assert_nil access.notice

      used 0.01
      allowance.settle
      # 1.60 over two requests, and five at two cents.
      assert_equal({state: "low", message: "About 1 AI request left this month. More on January 1.", more: nil, own_key: "/account/teams/#{@team.to_param}/ai"}, access.notice)

      @team.ai_spends.delete_all
      80.times { |n| Spend.create!(team: @team, usage_id: 9000 + n, request: "r#{n}", month: Date.new(2026, 12, 1), monthly_micros: 20_000) }
      assert_equal "About 20 AI requests left this month. More on January 1.", access.notice[:message]
    end

    test "bought AI is used after the monthly amount, and stays over the first" do
      limits per_team: "2"
      allowance.add(5, reference: "stripe:pi_1")
      used 1
      allowance.settle
      assert_equal 5_000_000, allowance.balance

      used 2.5
      allowance.settle
      assert_equal [[1_000_000, 0, 0], [1_000_000, 1_500_000, 0]], spends
      assert_nil access.refusal

      travel_to Time.utc(2027, 1, 2)
      assert_equal 3_500_000, allowance.balance
      used 1
      allowance.settle
      assert_equal 3_500_000, allowance.balance
    end

    test "a payment is added once, and never for another team or amount" do
      limits per_team: "2"
      first = allowance.add("5", reference: "stripe:pi_1")
      assert_equal first, allowance.add(5, reference: "stripe:pi_1")
      assert_equal 5_000_000, allowance.balance
      assert_raises(Allowance::Mismatch) { allowance.add(6, reference: "stripe:pi_1") }
      assert_raises(Allowance::Mismatch) { Allowance.new(create(:team)).add(5, reference: "stripe:pi_1") }
      [[0, "a"], [-1, "a"], ["five", "a"], [nil, "a"], [5, ""]].each do |amount, reference|
        assert_raises(ArgumentError, amount.inspect) { allowance.add(amount, reference: reference) }
      end
      assert_equal 1, Credit.count
    end

    test "what was used before a payment isn't paid from it" do
      limits per_team: "2"
      used 2.4
      allowance.add(5, reference: "stripe:pi_1")
      assert_equal 5_000_000, allowance.balance
      assert_equal [[2_000_000, 0, 400_000]], spends
    end

    test "a refund takes back what is left of that payment, once" do
      limits per_team: "0"
      allowance.add(5, reference: "stripe:pi_1")
      allowance.add(10, reference: "stripe:pi_2")
      used 6
      credit = allowance.take_back(reference: "stripe:pi_2")
      assert_equal [1_000_000, 9_000_000, 0], [credit.used_micros, credit.taken_back_micros, credit.left]
      assert_equal 0, allowance.balance

      allowance.take_back(reference: "stripe:pi_2")
      allowance.take_back(reference: "stripe:pi_1")
      assert_equal [0, 9_000_000], Credit.order(:id).pluck(:taken_back_micros)
      assert_equal 0, allowance.balance

      # A late copy of the payment doesn't bring it back.
      allowance.add(10, reference: "stripe:pi_2")
      assert_equal 0, allowance.balance
      assert_equal "Your team has no AI left to use.", access.refusal
    end

    test "a refund leaves other payments and other teams alone" do
      other = create(:team)
      Allowance.new(other).add(5, reference: "stripe:theirs")
      allowance.add(5, reference: "stripe:pi_1")
      allowance.add(3, reference: "stripe:pi_2")
      assert_raises(Allowance::Mismatch) { allowance.take_back(reference: "stripe:theirs") }
      allowance.take_back(reference: "stripe:pi_1")
      assert_equal 3_000_000, allowance.balance
      assert_equal 5_000_000, Allowance.new(other).balance
    end

    test "the database refuses a payment used for more than it was" do
      credit = allowance.add(5, reference: "stripe:pi_1")
      assert_raises(ActiveRecord::StatementInvalid) { credit.update!(used_micros: 5_000_001) }
    end

    test "the limit for all teams stops monthly amounts, and bought AI goes on" do
      limits per_team: "2", all_teams: "3"
      other = create(:team)
      used 2, team: other
      access(other).refusal
      used 1.2
      assert_equal "AI is off for everyone for now. It's back on January 1.", access.refusal

      allowance.add(5, reference: "stripe:pi_1")
      assert_nil access.refusal
      used 1
      allowance.settle
      assert_equal 4_000_000, allowance.balance
      assert_equal 3_200_000, Spend.unbought, "what was bought isn't in it"
    end

    test "deleting a team doesn't give all teams its amount again" do
      limits per_team: "2", all_teams: "2"
      other = create(:team)
      used 2, team: other
      access(other).refusal
      Allowance.new(other).add(1, reference: "stripe:pi_9")
      assert other.destroy
      assert_not_nil access.refusal
      assert_equal [nil], Credit.pluck(:team_id)
    end

    test "a team's own amount wins, also when no other limit is set" do
      @team.update!(ai_monthly_limit: 1)
      used 1
      assert_not_nil access.refusal
      assert_not access(create(:team)).limited?

      limits per_team: "0.5"
      @team.update!(ai_monthly_limit: 4)
      assert_nil access.refusal
    end

    test "a call with no known cost is priced from its tokens, or counts as a usual request" do
      limits per_team: "2"
      used nil, model: "unheard-of", input_tokens: 10_000, output_tokens: 1_000, status: "failed"
      used nil, status: "cancelled"
      used nil, input_tokens: 0, output_tokens: 0, status: "failed"
      used nil, status: "pending"
      travel 1.minute
      with_prices { allowance.settle }
      assert_equal [45_000, 20_000, 0], spends.map(&:first)
    end

    test "whoever runs the app hears once at 80% and once at 100%" do
      limits per_team: "2", notes_to: "ops@example.com"
      heard = lambda do |dollars|
        used dollars
        ActionMailer::Base.deliveries.clear
        allowance.settle
        ActionMailer::Base.deliveries.map { |mail| [mail.to, mail.subject[/\d+%/]] }
      end
      assert_equal [[], [[["ops@example.com"], "80%"]], [], [[["ops@example.com"], "100%"]], []], [1.5, 0.2, 0.1, 1, 1].map(&heard)
    end

    test "without a limit a call isn't tied to the team, so a limit set later starts from nothing" do
      allowance.spend("chat") { assert_nil RubyLLM::Accounting::Usage.owner }
    end

    test "bought AI never pays for a call made before it was bought" do
      used 10, at: 5.days.ago
      allowance.add(5, reference: "stripe:pi_1")
      limits per_team: "2"
      allowance.settle
      assert_equal 5_000_000, allowance.balance
      assert_equal [[2_000_000, 0, 8_000_000]], spends
    end

    test "a refund that comes before its payment holds" do
      2.times { allowance.take_back(reference: "stripe:pi_1") }
      2.times { allowance.add(5, reference: "stripe:pi_1") }
      assert_equal [[5_000_000, 5_000_000]], Credit.pluck(:amount_micros, :taken_back_micros)

      allowance.take_back(reference: "stripe:pi_2", total: 2)
      allowance.add(5, reference: "stripe:pi_2")
      assert_equal 3_000_000, allowance.balance
    end

    test "refunds of part of a payment take back their total, never more than is left" do
      limits per_team: "0"
      allowance.add(5, reference: "stripe:pi_1")
      2.times { allowance.take_back(reference: "stripe:pi_1", total: 2) }
      assert_equal 3_000_000, allowance.balance
      allowance.take_back(reference: "stripe:pi_1", total: 1)
      assert_equal 3_000_000, allowance.balance, "an older message, late"
      used 2.5
      allowance.take_back(reference: "stripe:pi_1", total: 4)
      assert_equal [0, 2_500_000], [allowance.balance, Credit.last.taken_back_micros]
      assert_raises(ArgumentError) { allowance.take_back(reference: "stripe:pi_1", total: 0) }
    end

    test "a stopped reply counts for the text that arrived" do
      limits per_team: "2"
      with_prices do
        allowance.spend("chat", id: "chat-1") do |request|
          request.heard(RubyLLM::Chunk.new(role: :assistant, content: "a" * 400_000))
          request.reply_done
          request.heard(RubyLLM::Chunk.new(role: :assistant, content: "a" * 40_000))
          used 0.015, status: "succeeded", workflow_id: "chat-1"
          used 0.015, status: "cancelled", workflow_id: "chat-1", input_tokens: 5_000, output_tokens: 1
        end
      end
      # 5,000 tokens in at $3 a million, 10,000 out at $15.
      assert_equal [15_000, 165_000], spends.map(&:first)
    end

    test "a reply that broke off counts for its text, and earlier calls of the request don't" do
      limits per_team: "2"
      with_prices do
        allowance.spend("chat", id: "chat-1") do |request|
          used 0.015, workflow_id: "chat-1"
          request.heard(RubyLLM::Chunk.new(role: :assistant, content: "a" * 40_000))
          used 0.015, workflow_id: "chat-1", input_tokens: 5_000, output_tokens: 1
        end
      end
      assert_equal [15_000, 165_000], spends.map(&:first)
    end

    test "a stopped reply is charged by its own request, whoever looks first" do
      limits per_team: "2"
      with_prices do
        allowance.spend("chat", id: "chat-1") do |request|
          request.heard(RubyLLM::Chunk.new(role: :assistant, content: "a" * 40_000))
          used 0.015, status: "cancelled", workflow_id: "chat-1", input_tokens: 5_000, output_tokens: 1
          Thread.new { ApplicationRecord.connection_pool.with_connection { allowance.settle } }.join
          assert_empty spends
        end
        assert_equal [165_000], spends.map(&:first)

        # Its process died before it could.
        used 0.015, status: "cancelled", workflow_id: "chat-2"
        allowance.settle
        assert_equal 1, spends.size
        travel 1.minute
        allowance.settle
        assert_equal [165_000, 15_000], spends.map(&:first)
      end
    end

    test "text counts for about as many tokens as its language takes" do
      heard = lambda do |text|
        Request.new(id: "a", team: @team).tap { |request| request.heard(RubyLLM::Chunk.new(role: :assistant, content: text)) }.tokens_heard
      end
      assert_equal 100, heard["word" * 100]
      assert_in_delta 100, heard["春" * 100], 10
      assert_in_delta 65, heard["ж" * 100], 10
    end

    test "an amount no payment can have is refused" do
      limits per_team: "2"
      assert_raises(ArgumentError) { allowance.take_back(reference: "stripe:pi_1", total: 10**15) }
      assert_raises(ArgumentError) { allowance.add(10**15, reference: "stripe:pi_1") }
    end

    test "what is running stops once the team is more than 10% over" do
      assert_not allowance.overrun?, "no limit"
      limits per_team: "2"
      used 2.2
      assert_not allowance.overrun?
      used 0.01
      assert allowance.overrun?
      allowance.add(1, reference: "stripe:pi_1")
      assert_not allowance.overrun?
    end

    test "the provider's own count wins over the text that arrived" do
      request = Request.new(id: "a", team: @team)
      request.heard(RubyLLM::Chunk.new(role: :assistant, content: nil, output_tokens: 1))
      request.heard(RubyLLM::Chunk.new(role: :assistant, content: "a" * 400))
      assert_equal 100, request.tokens_heard
      request.heard(RubyLLM::Chunk.new(role: :assistant, content: nil, output_tokens: 70))
      assert_equal 0, request.tokens_heard
    end

    test "a thread that outlives a request isn't part of it" do
      limits per_team: "2"
      gate = Queue.new
      thread = nil
      allowance.spend("chat") { thread = Thread.new { gate.pop && Request.current } }
      gate << true
      assert_nil thread.value
    end

    test "a call through #spend is recorded with its team, and a tool's own call is part of the request" do
      limits per_team: "2"
      seen = []
      owner = -> { seen << [RubyLLM::Accounting::Usage.owner, RubyLLM::Accounting::Usage.workflow[:workflow_id]] }
      allowance.spend("chat", id: "chat-1") do
        owner.call
        allowance.spend("draft") { owner.call }
      end
      assert_equal [[@team, "chat-1"]] * 2, seen
      assert_nil RubyLLM::Accounting::Usage.owner
    end

    test "a limit that isn't an amount stops the app from starting" do
      ["$2", "two", "-1", "2,50"].each do |typo|
        config = Llm::Configuration.new(credentials: {}, env: {"AI_MONTHLY_LIMIT_PER_TEAM" => typo})
        assert_raises(ArgumentError, typo) { config.ai_monthly_limit_per_team }
      end
      config = Llm::Configuration.new(credentials: {llm: {monthly_limit_per_team: 2, monthly_limit_all_teams: "50.5"}}, env: {})
      assert_equal [2, 50.5], [config.ai_monthly_limit_per_team, config.ai_monthly_limit_all_teams]
    end

    test "the drafter, the analysis and their tools say why instead of making something up" do
      limits per_team: "0"
      user = create(:onboarded_user)
      @team = user.current_team
      campaign = create(:campaign, team: @team)
      why = "Your team has no AI left to use."

      draft = CampaignDrafter.new(team: @team, brief: "Spring").call
      assert_equal [[why], "", false], [draft.errors, draft.markdown_body, draft.success?]
      assert_equal why, PostSendAnalyst.new(campaign: campaign).call

      context = Mcp::Tool::Context.new(user: user, team: @team)
      assert_equal({configured: true, error: why}, Mcp::Tools::Llm::DraftCampaign.new.invoke(arguments: {"brief" => "x"}, context: context))
      assert_equal({configured: true, error: why}, Mcp::Tools::Llm::AnalyzeSend.new.invoke(arguments: {"campaign_id" => campaign.id}, context: context))
    end
  end
end
