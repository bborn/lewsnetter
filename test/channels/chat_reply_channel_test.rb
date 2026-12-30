# frozen_string_literal: true

require "test_helper"
require "support/ai_limits"
require "support/swaps_methods"

# Between the page and the worker that runs a reply. Jobs wait here until a test
# runs them, as they do when the worker is busy.
class ChatReplyChannelTest < ActionCable::Channel::TestCase
  include ScriptedAgent
  include AILimits
  include SwapsMethods
  include ActiveJob::TestHelper

  tests ChatChannel

  setup do
    owner = create(:onboarded_user)
    @team = owner.current_team
    @user = create(:onboarded_user)
    @membership = create(:membership, team: @team, user: @user, role_ids: [Role.admin.id])
    @chat = @team.chats.create!(user: @user, model: @model)
    @campaign = create(:campaign, team: @team, subject: "Spring launch")
    @reader = create(:subscriber, team: @team, external_id: "ada")
    stub_connection current_user: @user
    subscribe chat_id: @chat.id
    @adapter_before = ChatReplyJob.queue_adapter
    ChatReplyJob.queue_adapter = :test
    stub_replies "Hello."
  end

  teardown { ChatReplyJob.queue_adapter = @adapter_before }

  def waiting = ChatReplyJob.queue_adapter.enqueued_jobs

  # Runs the jobs that wait now, not the ones they make.
  def work
    waiting.shift(waiting.size).each { |job| ActiveJob::Base.execute(job) }
  end

  def say(words = "Hello") = perform(:send_message, content: words)

  def events = broadcasts(ChatChannel.broadcasting_for(ChatChannel.stream_key(@chat))).map { |payload| JSON.parse(payload) }

  def types = events.map { |event| event["type"] }

  def saved(role) = @chat.messages.where(role: role).where.not(content: [nil, ""]).order(:id).pluck(:content)

  def refused = transmissions.last.values_at("type", "message")

  def track(name = "came by") = tool_call(:events_track, external_subscriber_id: "ada", name: name)

  def ask_to_delete
    stub_replies tool_call(:campaigns_delete, id: @campaign.id), "Deleted."
    say "Delete it"
    work
    @chat.reload.pending_questions.sole
  end

  test "a message sets a timer, which stops with the test" do
    say
    timer = NoTimersLeft::TIMERS.sole
    assert_equal ChatChannel::PATIENCE, timer.initial_delay
    assert timer.pending?
    NoTimersLeft.stop
    assert timer.cancelled?
  end

  test "the job holds the reply's id and nothing else, and the row no words" do
    say "A secret message"
    assert_equal [[ChatReply.sole.id]], waiting.map { |job| job["arguments"] }
    assert_not_includes ChatReply.sole.attributes.to_s + waiting.to_s, "secret"
    assert_equal ["message_full"], types
    assert @chat.replying?
    work
    assert_equal ["Hello."], saved("assistant")
    assert_empty ChatReply.all
    assert_not @chat.replying?
  end

  test "a chat takes one message at a time, a person two, a team four, everyone twelve" do
    say
    say "Again"
    assert_equal ["error", ChatChannel::BUSY[:chat]], refused

    row = ->(user, team) { ChatReply.take(team.chats.create!(user: user, model: @model)) }
    assert_kind_of ChatReply, row.call(@user, @team)
    assert_equal :person, row.call(@user, @team)
    colleague, other = Array.new(2) { create(:onboarded_user) }
    2.times { assert_kind_of ChatReply, row.call(colleague, @team) }
    assert_equal :team, row.call(other, @team)
    8.times do
      user = create(:onboarded_user)
      assert_kind_of ChatReply, row.call(user, user.current_team)
    end
    assert_equal :everyone, row.call(other, other.current_team)
    assert_equal ChatReply::AT_ONCE, ChatReply.count
    workers = YAML.safe_load(ERB.new(Rails.root.join("config/queue.yml").read).result, aliases: true)["production"]["workers"]
    assert_equal ChatReply::AT_ONCE, workers.find { |worker| worker["queues"] == ["replies"] }["threads"]
  end

  test "a chat that a web process from before still answers takes no message" do
    @chat.update_columns(claim_token: "old", claimed_until: 1.minute.from_now)
    say
    assert_equal ["error", ChatChannel::BUSY[:chat]], refused
    assert_empty ChatReply.all
    assert_empty @chat.messages.where(role: "user")
  end

  test "a message whose job can't be made comes back" do
    swapping(ChatReplyJob, :perform_later, ->(*) { raise ActiveRecord::StatementInvalid, "no such table: solid_queue_jobs" }) { say "Keep me" }
    assert_equal ["error", "Keep me"], transmissions.last.values_at("type", "content")
    assert_equal %w[message_full message_gone], types
    assert_empty ChatReply.all
    assert_empty saved("user")
    say
    work
    assert_equal ["Hello."], saved("assistant")
  end

  test "a Yes whose job can't be made isn't kept" do
    question = ask_to_delete
    swapping(ChatReplyJob, :perform_later, ->(*) { raise ActiveRecord::StatementInvalid, "locked" }) { perform :approve, tool_call_id: question.id }
    assert_equal %w[error approval_request], transmissions.last(2).map { |sent| sent["type"] }
    assert_empty ChatReply.all
    assert_equal [question.id], @chat.reload.pending_questions.map(&:id)
    perform :approve, tool_call_id: question.id
    work
    assert_not Campaign.exists?(@campaign.id)
  end

  test "Yes in one tab and No in another: the first one counts" do
    {approve: false, decline: true}.each do |first, stays|
      @campaign = create(:campaign, team: @team)
      question = ask_to_delete
      perform first, tool_call_id: question.id
      perform((first == :approve) ? :decline : :approve, tool_call_id: question.id)
      assert_equal 1, waiting.size
      work
      assert_equal stays, Campaign.exists?(@campaign.id), first
    end
  end

  test "Yes and then Stop before it starts: the call never runs, also not with the next message" do
    question = ask_to_delete
    perform :approve, tool_call_id: question.id
    perform :stop
    assert_empty ChatReply.all
    work
    stub_replies "Fine."
    say "Something else"
    work
    assert Campaign.exists?(@campaign.id)
    assert_match(/denied the campaigns_delete tool call/, saved("tool").sole)
    assert_equal "Fine.", saved("assistant").last
  end

  test "Stop before a worker takes it: nothing is asked, and the next message is answered" do
    say
    perform :stop
    assert_empty ChatReply.all
    work
    assert_empty saved("assistant")
    say "Now"
    work
    assert_equal ["Hello."], saved("assistant")
  end

  test "Stop while the worker is dead: the next run ends it" do
    say
    ChatReply.sole.claim
    perform :stop
    assert ChatReply.sole.stopped
    ChatReply.update_all(claimed_at: 2.minutes.ago)
    waiting.clear
    UnfinishedRepliesJob.perform_now
    work
    assert_empty saved("assistant")
    assert_empty ChatReply.all
  end

  test "Stop long after the worker died ends it at once" do
    say
    ChatReply.sole.claim
    ChatReply.update_all(claimed_at: 2.minutes.ago)
    perform :stop
    assert_empty ChatReply.all
    assert_empty saved("assistant")
  end

  test "a reply that is handed over many times goes on, and the page hears of each" do
    say
    reply = ChatReply.sole
    waiting.clear
    (ChatReply::RUNS + 2).times { assert_equal :handed_over, Chats::Runner.new(reply.reload, stopping: -> { true }).call }
    ChatReplyJob.perform_now(reply.id)
    assert_equal ["Hello."], saved("assistant")
    assert_equal ChatReply::RUNS + 2, events.count { |event| event["type"] == "again" }
  end

  test "Stop during a call keeps what it did, and the next message is answered" do
    stub_replies track, "Noted."
    say
    original = Mcp::Tools::Events::Track.instance_method(:call)
    chat = @chat
    Mcp::Tools::Events::Track.define_method(:call) do |arguments:, context:|
      original.bind_call(self, arguments: arguments, context: context).tap { ChatReply.where(chat_id: chat.id).update_all(stopped: true) }
    end
    work
    assert_equal 1, @reader.events.count
    assert_empty saved("assistant")
    assert_empty ChatReply.all
    stub_replies "Yes?"
    say "And now"
    work
    assert_equal ["Yes?"], saved("assistant")
  ensure
    Mcp::Tools::Events::Track.define_method(:call, original)
  end

  test "Stop also reaches a run that waits for the provider" do
    say
    ChatReply.sole.claim
    Chat.where(id: @chat.id).update_all(claim_token: "run", claimed_until: 1.minute.from_now)
    perform :stop
    assert Chat.find(@chat.id).cancelled
  end

  test "Stop when nothing runs does nothing to the next reply" do
    perform :stop
    say
    work
    perform :stop
    say "More"
    work
    assert_equal ["Hello.", "Hello."], saved("assistant")
  end

  # Each of these takes the chat away from the person, in another way.
  {
    "leaves the team" => ->(test) { test.membership.delete },
    "deletes the team" => ->(test) { test.team.update_columns(deletion_requested_at: Time.current) }
  }.each do |what, lose|
    test "somebody who #{what} while the reply waits: nothing is asked" do
      stub_replies track, "Noted."
      say
      lose.call(self)
      work
      assert_empty saved("assistant")
      assert_equal 0, @reader.events.count
      assert_empty ChatReply.all
    end

    test "somebody who #{what} after a Yes: the call doesn't run" do
      question = ask_to_delete
      perform :approve, tool_call_id: question.id
      lose.call(self)
      work
      assert Campaign.exists?(@campaign.id)
      assert_empty ChatReply.all
    end

    test "somebody who #{what} during the reply: the next step isn't taken" do
      stub_replies track, track("again"), "Noted."
      say
      page = self
      original = ChatChannel.method(:broadcast_to)
      swapping(ChatChannel, :broadcast_to, ->(key, payload) {
        lose.call(page) if payload[:type] == "tool_result"
        original.call(key, payload)
      }) { work }
      assert_equal ["came by"], @reader.events.pluck(:name)
      assert_empty saved("assistant")
      assert_empty ChatReply.all
    end
  end

  attr_reader :membership, :team

  test "somebody who may no longer delete says yes: the call is refused" do
    question = ask_to_delete
    perform :approve, tool_call_id: question.id
    @membership.update!(role_ids: [])
    work
    assert Campaign.exists?(@campaign.id)
    assert_includes saved("tool").sole, Mcp::Tool::Base::NOT_ALLOWED
  end

  test "the amount runs out while the reply waits, or while it is started again" do
    limits per_team: "2"
    say
    used 3
    work
    assert_equal [access.refusal], saved("assistant")
    assert_empty ChatReply.all
  end

  test "with no limit set, nothing is counted" do
    say
    work
    assert_equal 0, @team.ai_spends.count
  end

  test "a job for a reply that isn't there does nothing" do
    say
    [0, ChatReply.sole.id + 1, "x", nil].each { |id| ChatReplyJob.new(id).perform_now }
    assert_empty saved("assistant")
    work
    waiting.clear
    ChatReplyJob.new(1).perform_now
    assert_equal ["Hello."], saved("assistant")
  end

  test "what the provider's error repeats isn't passed on" do
    say "A secret message"
    stub_replies RubyLLM::BadRequestError.new("key sk-ant-1 can't read A secret message")
    log = StringIO.new
    swapping(Rails, :logger, ->(*) { @quiet ||= ActiveSupport::Logger.new(log) }) { work }
    assert_match(/turn failed: RubyLLM::BadRequestError/, log.string)
    assert_no_match(/secret|sk-ant/, log.string + saved("assistant").to_s + events.reject { |event| event["type"] == "message_full" && event["role"] == "user" }.to_s)
    assert_empty ChatReply.all
  end

  test "an error the reply can't handle is passed on by its name only" do
    say "A secret message"
    boom = ->(*) { raise "A secret message" }
    error = swapping(Chats::Runner, :new, boom) { assert_raises(ChatReplyJob::Failed) { work } }
    assert_equal ["RuntimeError", nil], [error.message, error.cause]
  end

  test "a worker that stops hands the reply over, and nothing is done twice" do
    stub_replies track, "Noted."
    say
    stopping = false
    reply = ChatReply.sole
    waiting.clear
    original = ChatChannel.method(:broadcast_to)
    result = swapping(ChatChannel, :broadcast_to, ->(key, payload) {
      stopping = true if payload[:type] == "tool_result"
      original.call(key, payload)
    }) { Chats::Runner.new(reply, stopping: -> { stopping }).call }
    assert_equal :handed_over, result
    assert_nil reply.reload.run_token
    assert_equal 1, @reader.events.count
    assert_empty saved("assistant")

    ChatReplyJob.new(reply.id).perform_now
    assert_equal 1, @reader.events.count
    assert_equal ["Noted."], saved("assistant")
    assert_equal [reply.turn], events.map { |event| event["turn"] }.compact.uniq
    assert_equal 1, events.count { |event| event["type"] == "again" }
  end

  test "a reply that has taken too long ends and says so" do
    say
    ChatReply.update_all(started_at: 11.minutes.ago, runs: 1)
    work
    assert_equal [Chats::Runner::TOO_LONG], saved("assistant")
    assert_empty ChatReply.all
  end

  test "a reply no worker takes says so" do
    say
    reply = ChatReply.sole
    connection = @subscription
    told = Chats::Events.new(@chat, turn: reply.turn)
    connection.send(:nobody_took, told)
    assert_equal "notice", events.last["type"]
    assert_match(/background worker/, events.last["html"])
  end

  test "a reply that never got a job gets one, and half a row goes" do
    say
    waiting.clear
    half = ChatReply.take(@team.chats.create!(user: @user, model: @model))
    UnfinishedRepliesJob.perform_now
    assert_empty waiting, "too soon"
    ChatReply.update_all(updated_at: 2.minutes.ago)
    UnfinishedRepliesJob.perform_now
    assert_equal 1, waiting.size
    assert_not ChatReply.exists?(half.id)
    work
    assert_equal ["Hello."], saved("assistant")
  end

  test "a reply goes with its chat, its person and its team" do
    say
    assert_difference(-> { ChatReply.count }, -1) { @chat.destroy! }
  end
end
