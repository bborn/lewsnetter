# frozen_string_literal: true

require "test_helper"
require "support/reply_workers"

# A reply and the workers that run it, each a process of its own. Whatever
# happens to one of them, what a call changes is changed once.
class Chats::TwoProcessesTest < ActiveSupport::TestCase
  include ReplyWorkers
  include ActiveJob::TestHelper

  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    @reader = create(:subscriber, team: @team, external_id: "ada")
    @chat = @team.chats.create!(user: @user, model: @model)
  end

  def ask(words = "Note that Ada came by")
    message = @chat.messages.create!(role: "user", content: words)
    ChatReply.take(@chat, message: message)
  end

  def track = tool_call(:events_track, external_subscriber_id: "ada", name: "came by")

  def noted = Event.where(subscriber_id: @reader.id, name: "came by").count

  def said = @chat.messages.where(role: "assistant").where.not(content: [nil, ""]).order(:id).pluck(:content)

  def types(**from) = events(**from).map { |event| event["type"] }

  test "several workers on one reply: one runs it" do
    reply = ask
    stub_replies track, "Noted.", interval: 0.2
    start = IO.pipe
    pids = Array.new(4) { worker(reply, start: start) }
    let_go(start)

    assert_equal %w[held held held over], pids.map { |pid| result_of(pid) }.sort
    assert_equal 1, noted
    assert_equal ["Noted."], said
    assert_empty ChatReply.all
    assert_equal 1, events.map { |event| event["pid"] }.uniq.size
  end

  test "a worker that wakes up after another took over does and says nothing more" do
    %i[asked words called changed].each do |point|
      reply = ask
      stub_replies track, "Noted by the first."
      old = worker(reply, at: point)
      freeze_worker(old)
      a_minute_passes
      before = noted

      stub_replies "Noted by the second."
      assert_equal "over", result_of(worker(reply)), point
      assert_equal "Noted by the second.", said.last
      following = ask("And something else")
      heard = events(pid: old).size
      sleep Chats::Runner::LOOK_EVERY # as after a real minute
      thaw(old)
      assert_equal "held", result_of(old), point

      # Frozen just before its change, a worker still makes that one when it
      # wakes. The model was told that the call may have worked.
      assert_operator noted - before, :<=, (point == :called) ? 1 : 0, point
      assert_equal heard, events(pid: old).size, point
      assert_equal "Noted by the second.", said.last
      assert_equal [following.id], ChatReply.ids, "the next reply keeps its place"
      following.delete
      Event.delete_all
    end
  end

  # When the worker is killed, how many changes there are before the next run.
  {asked: 0, called: 0, changed: 1}.each do |point, changes|
    test "a worker killed at #{point}: the next one finishes, and nothing is changed twice" do
      reply = ask
      stub_replies track, "Noted."
      pid = worker(reply, at: point)
      kill(pid)
      assert_equal changes, noted

      # Straight away it isn't known to be dead.
      UnfinishedRepliesJob.perform_now
      assert ChatReply.exists?(reply.id)

      stub_replies track, "Done."
      the_check_runs
      if point == :asked
        assert_equal 1, noted
        assert_equal ["Done."], said
      else
        assert_equal changes, noted, "the same tool waits for a Yes"
        question = @chat.reload.pending_questions.sole
        assert_equal "events_track", question.tool_call.name
        ask = events.rfind { |event| event["type"] == "approval_request" }
        assert_match(/cut off/, ask["html"])
      end
      assert_empty ChatReply.all
    end
  end

  test "Stop soon after a worker died in a call: the reply ends without an error" do
    %i[called changed].each do |point|
      reply = ask
      stub_replies track, "Noted."
      kill(worker(reply, at: point))
      # As ChatChannel#stop does while the dead run still counts as alive.
      reply.update_columns(stopped: true)
      assert_equal 1, Chat.where(id: @chat.id, claimed_until: Time.current..).update_all(cancelled: true), point

      before = noted
      the_check_runs
      assert_empty said, point
      assert_equal [before, true], [noted, ChatReply.none?], point
    end
    stub_replies "Hello."
    result_of(worker(ask("Hi")))
    assert_equal ["Hello."], said
  end

  test "killed in the middle of the words: they are written again, once" do
    reply = ask("Hello")
    stub_replies "Hello there, Ada", interval: 0.15
    pid = worker(reply, at: :words)
    kill(pid)
    first = events(pid: pid)
    assert_includes types(pid: pid), "chunk"

    stub_replies "Hello again."
    the_check_runs
    assert_equal ["Hello again."], said
    second = events(pid: Process.pid)
    assert_equal "again", second.first["type"]
    assert_operator second.first["run"], :>, first.last["run"]
    assert_equal first.last["turn"], second.first["turn"]
  end

  # The test email goes to the person who chats, and needs no Yes.
  test "a test email that was going out when the worker died isn't sent again without a Yes" do
    campaign = create(:campaign, team: @team)
    outbox = @folder.join("outbox")
    sent = SesSender::Result.new(message_ids: ["1"], failed: [], suppressed: [])
    original = SesSender.method(:send_bulk)
    SesSender.define_singleton_method(:send_bulk) { |**| outbox.write("sent\n", mode: "a") && sent }
    reply = ask("Send me a test")
    stub_replies tool_call(:campaigns_send_test, id: campaign.id), "Sent."
    kill(worker(reply, at: :changed))
    assert_equal 1, outbox.readlines.size

    stub_replies tool_call(:campaigns_send_test, id: campaign.id), "Sent."
    the_check_runs
    assert_equal 1, outbox.readlines.size
    question = @chat.reload.pending_questions.sole

    @chat.answer(question)
    ChatReply.take(@chat, message: @chat.messages.where(role: "user").last).then { |next_run| result_of(worker(next_run)) }
    assert_equal 2, outbox.readlines.size, "a Yes sends it"
  ensure
    SesSender.define_singleton_method(:send_bulk, original)
  end

  test "a delete somebody said yes to: killed before it, during it and after it" do
    %i[answered called changed].each do |point|
      campaign = create(:campaign, team: @team)
      other = create(:campaign, team: @team)
      reply = ask("Delete it")
      stub_replies tool_call(:campaigns_delete, id: campaign.id), "Deleted."
      result_of(worker(reply))
      assert Campaign.exists?(campaign.id)
      @chat = Chat.find(@chat.id)
      @chat.answer(@chat.pending_questions.sole)
      again = ChatReply.take(@chat, message: @chat.messages.where(role: "user").last)
      kill(worker(again, at: point))
      assert_equal point == :changed, !Campaign.exists?(campaign.id), point

      stub_replies tool_call(:campaigns_delete, id: other.id), "Deleted."
      the_check_runs
      assert_equal point == :called, Campaign.exists?(campaign.id), "#{point}: a Yes that hadn't started is used, one that was cut off isn't"
      assert Campaign.exists?(other.id), "#{point}: the next delete needs its own Yes"
      @chat = Chat.find(@chat.id)
      assert_equal other.id, @chat.pending_questions.sole.tool_call.arguments["id"]
      Chats::OpenCalls.close(Chats::Setup.ready(@chat, AI::Access.new(@team)), ChatChannel::DECLINED_NOTE)
    end
  end

  test "a reply that kills its worker every time ends, and says so" do
    reply = ask
    stub_replies "Never."
    (1..ChatReply::RUNS).each do |run|
      kill(worker(reply, at: :asked))
      assert_equal run, reply.reload.runs
      a_minute_passes
    end

    UnfinishedRepliesJob.perform_now
    assert_equal [Chats::Runner::TOO_OFTEN], said
    assert_empty ChatReply.all
    assert_match(/cut off several times/, events.rfind { |event| event["type"] == "message_full" }["html"])
  end

  test "messages from everywhere at once never take more places than there are" do
    people = Array.new(5) { create(:onboarded_user, email: "p#{SecureRandom.hex(4)}@example.com").tap { |user| create(:membership, team: @team, user: user, user_email: user.email) } }
    chats = people.flat_map { |person| Array.new(4) { @team.chats.create!(user: person, model: @model).id } }
    start = IO.pipe
    pids = Array.new(4) do |part|
      @workers << fork do
        wait_for(start)
        chats.each_slice(4).map { |mine| mine[part] }.each { |id| ChatReply.take(Chat.find(id)) }
      ensure
        exit!(0)
      end
      @workers.last
    end
    let_go(start)
    pids.each { |pid| Timeout.timeout(20) { Process.wait(pid) } }

    assert_equal ChatReply::PER_TEAM, ChatReply.count
    assert_operator ChatReply.group(:user_id).count.values.max, :<=, ChatReply::PER_PERSON
    stranger = create(:onboarded_user, email: "stranger@example.com")
    assert_kind_of ChatReply, ChatReply.take(stranger.current_team.chats.create!(user: stranger, model: @model))
  end
end
