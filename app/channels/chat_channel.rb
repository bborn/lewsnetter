# frozen_string_literal: true

# ActionCable channel for the in-app agent chat.
#
# Subscribe with chat_id; client `perform("send_message", {content})` runs a
# turn. ruby_llm handles memory, the tool loop, and persistence — we just
# wire its callbacks into broadcasts so the UI updates live.
#
# A call to a tool that declares requires_approval pauses the turn. The
# panel shows it with Approve and Decline, which `perform("approve" |
# "decline", {tool_call_id})` answer; the turn then carries on. The
# decision lives on the tool call row, so a reload still shows the call.
#
# Event payloads (all carry `type` and `chat_id`):
#   {type: "message_start",  message_id, role}                        — empty bubble appears
#   {type: "chunk",          message_id, content_delta}               — append text to bubble
#   {type: "message_end",    message_id, html}                        — replace bubble with final rendered HTML (markdown formatted)
#                                                                       (`aside` in the editor: it was said before a tool call)
#   {type: "tool_call",      tool_call_id, name, arguments}           — "→ Calling foo({...})"
#   {type: "tool_result",    tool_call_id, name, result_excerpt}      — "← result"
#   {type: "approval_request",  tool_call_id, html}                   — Approve/Decline card
#   {type: "approval_decided",  tool_call_id, approved}               — the card's buttons go
#   {type: "turn_start"}                                              — editor chats only
#   {type: "turn_end",       stopped, limit, allowance}               — editor chats only
#   {type: "notice",         html}                                    — why the turn stopped
#   {type: "allowance",      html}                                    — the panel's line about what is left (AI::Allowance)
#   {type: "error",          html, message, content}                  — the message wasn't taken; content goes back in the box
#
# A chat about an email (EmailBlocks::EditorChat) runs the same way in the
# email editor, which draws the conversation itself. It gets plain text
# (`content`, `summary`) in place of the `html`, and `ok` with each tool_result.
#
# Action Cable delivers broadcasts on several threads, so events can overtake
# each other. Each carries its `turn` and its place in that turn, `n`, and the
# page puts them back in order (app/javascript/chat_events.js).
class ChatChannel < ApplicationCable::Channel
  # What the model gets in place of a declined call's result.
  DECLINED_NOTE = "The user declined this call, so it did not run."
  MOVED_ON_NOTE = "The user sent a new message instead of approving this call, so it did not run."

  MAX_LENGTH = 8_000
  TOO_LONG = "That message is too long. Keep it under #{MAX_LENGTH.to_fs(:delimited)} characters."
  MANY_STEPS = "Stopped after many steps. Tell it to carry on if it isn't done."
  BUSY = {
    chat: "This chat is still working on the last message. Wait for it to finish, then send this again.",
    person: "You already have #{Chats::Turns::PER_PERSON} chats working on something. Wait for one to finish, then send this again.",
    everyone: "The agent is busy right now. Try again in a minute."
  }.freeze

  # The stream a chat broadcasts on: "chat:<GlobalID>". Don't hand the chat
  # itself to stream_for/broadcast_to. ruby_llm 2 makes acts_as_chat records
  # Enumerable over their messages, and ActionCable's broadcasting_for calls
  # Array(model), so the name would be built from the chat's messages and
  # change with every message saved.
  def self.stream_key(chat)
    chat.to_gid_param
  end

  def subscribed
    chat = Chat.find_by(id: params[:chat_id])
    unless authorized?(chat)
      reject
      return
    end

    @chat = chat
    stream_for self.class.stream_key(chat)
  end

  def send_message(data)
    return unless still_authorized?

    content = data["content"].to_s
    return if content.blank?
    return refuse(TOO_LONG, content) if content.length > MAX_LENGTH

    full = Chats::Turns.run(@chat) { take_turn(content, selected: data["selected"], line: data["line"], undone: data["undone"]) }
    refuse(BUSY.fetch(full), content) if full
  end

  # Stops the turn that is running, from this socket or another. What it
  # already changed stays. Not one of Chats::Turns, or it would wait for the
  # turn it is there to stop.
  def stop
    @chat.cancel if still_authorized?
  end

  def approve(data)
    # answer, not approve: approve records over a decision another tab made
    # since we read the call as pending; answer lets the first one stand.
    decide(data, approved: true) { |question| @chat.answer(question) }
  end

  def decline(data)
    decide(data, approved: false) { |question| @chat.decline(question, DECLINED_NOTE) }
  end

  private

  def editor
    @editor ||= EmailBlocks::EditorChat.new(@chat) if @chat.campaign_id
  end

  # A subscription lives as long as the socket, so the check in
  # #subscribed goes stale once the user leaves the team.
  def still_authorized?
    return false if @chat.nil?
    return true if authorized?(@chat)

    stop_all_streams
    false
  end

  # Read fresh each time: what a team may use, and on whose key, can change
  # while a chat is open.
  def access = AI::Access.new(Team.find_by!(id: @chat.team_id))

  # A turn that stops for an approval carries on as the same request.
  def spend(&)
    @access.spend("chat", id: "chat-#{@chat.id}-#{@turn}", &)
  end

  # What the page says about what is left. Empty when there is no limit.
  def allowance_shown
    now = access
    return {} unless now.limited?
    return {allowance: now.notice} if editor

    {html: ApplicationController.render(partial: "account/chats/allowance", locals: {notice: now.notice})}
  rescue => e
    Rails.logger.error("[chat] couldn't say what is left: #{e.class}: #{e.message}")
    {}
  end

  def take_turn(content, selected:, line: nil, undone: nil)
    start_turn
    # One for the whole turn, so it can't be checked on one key and run on another.
    @access = access

    if (why = @access.refusal)
      refuse(why, content)
      return transmit({type: "allowance", **allowance_shown})
    end

    unless @access.usable?
      user_msg = @chat.messages.create!(role: "user", content: content)
      broadcast_full_message(user_msg)
      not_configured = @chat.messages.create!(
        role: "assistant",
        content: "LLM not configured. Set credentials.llm.api_key (or ANTHROPIC_API_KEY) and restart."
      )
      broadcast_full_message(not_configured)
      return
    end

    run_turn(new_message: true) do |on_chunk|
      # ruby_llm takes no new message while a call waits for an answer, so
      # treat the message as the user moving on.
      decline_pending_approvals(MOVED_ON_NOTE)
      content = editor.request(content, selected: selected, line: line, undone: undone, context: tool_context) if editor
      @chat.ask(content, &on_chunk)
    end
  rescue => e
    turn_failed(e)
  end

  # Only this page hears of it, and gets the message back to send again.
  def refuse(why, content = nil)
    transmit({type: "error", message: why, content: content&.first(MAX_LENGTH * 2), html: %(<div class="text-rose-700 text-sm" role="alert">#{ERB::Util.html_escape(why)}</div>)})
  end

  # Records the user's answer to one pending call and carries the turn on.
  # The tool's ability is checked again when the call runs (Base#invoke).
  def decide(data, approved:, &answer)
    return unless still_authorized?

    question = pending_approvals.find { |q| q.id == data["tool_call_id"].to_s }
    # Already answered, e.g. by a second click or in another tab.
    return if question.nil?

    full = Chats::Turns.run(@chat) { carry_on(question, approved, &answer) }
    return unless full

    refuse(BUSY.fetch(full))
    # The page took the buttons away when one was pressed.
    transmit(approval_request(question))
  end

  def carry_on(question, approved)
    @access = access
    # A key of their own that can't be read runs nothing, so they can answer again.
    if @access.key == :team && (why = @access.refusal)
      refuse(why)
      return transmit(approval_request(question))
    end

    use_key
    yield question
    broadcast(type: "approval_decided", tool_call_id: question.id, approved: approved)
    run_turn(new_message: false) do |on_chunk|
      # They said yes to this call, so it runs whatever is left. Asking the model
      # to go on is another matter.
      @answering = true
      @chat.run_tools
      @answering = false
      raise RubyLLM::CancelledError if pending_approvals.empty? && (many_steps? || @access.refusal)

      @chat.complete(&on_chunk)
    end
  rescue => e
    turn_failed(e)
  end

  def approval_request(question)
    shown = editor ? {summary: Chats::ToolAdapter.approval_summary(question.tool_call, context: tool_context)} : {html: render_approval_html(question)}
    {type: "approval_request", tool_call_id: question.id, **shown}
  end

  def turn_failed(error)
    Rails.logger.error("[chat] turn failed: #{error.class}: #{error.message}\n#{Array(error.backtrace).first(8).join("\n")}")
    err = @chat.messages.create!(
      role: "assistant",
      content: @access&.explain(error) || "Sorry, that turn errored."
    )
    broadcast_full_message(err)
  end

  # The rule Ability grants Chat by (`team_id: user.team_ids, user_id:
  # user.id`), read fresh each time. Tools run against chat.team, so the
  # owner must still belong to that team on every turn.
  def authorized?(chat)
    chat.present? &&
      chat.user_id == current_user.id &&
      Membership.exists?(team_id: chat.team_id, user_id: current_user.id) &&
      (chat.campaign_id.nil? || EmailBlocks::EditorChat.new(chat).open?)
  end

  # Puts the chat on the turn's key. Before anything else, because the first
  # thing asked of the chat builds it, and that needs a key. The chat keeps its
  # settings from turn to turn, so they are set, or cleared, every time.
  def use_key
    # A chat that is built can't change its key and its provider together.
    model = @access.model_for(@chat)
    if model
      @chat, @editor = Chat.find(@chat.id), nil
      # They were on the old one.
      @broadcast_callbacks_registered = false
    end
    @chat.with_context(@access.context)
    @chat.with_model(model) if model
  end

  # Sets the chat up for a turn, yields the chunk handler to the block that
  # runs it (ask or complete), then shows any call left waiting for the
  # user. `new_message` is false when an approval resumes the turn, so the
  # last user message isn't broadcast twice.
  def run_turn(new_message:)
    @steps = new_message ? 0 : steps_so_far
    @answering = false
    use_key
    ctx = tool_context
    tools = editor ? editor.tools(ctx) : Chats::ToolAdapter.adapt_all(context: ctx)

    # Every request repeats the tools, the instructions and the conversation so
    # far. The provider keeps them for some minutes, and reading them back costs
    # a tenth. The mark on the instructions covers the tools too; with_caching
    # moves a second one along with the conversation.
    @chat.with_instructions(editor ? EmailBlocks::EditorChat::INSTRUCTIONS : system_prompt(ctx), cache_until_here: true)
    @chat.with_caching
    # with_tools adds, and the chat is the same one for every turn of this
    # subscription. nil clears what the last turn had.
    @chat.with_tools(nil)
    @chat.with_tools(*tools) if tools.any?

    @streamed_message_id = nil
    @user_message_broadcast = !new_message
    register_broadcast_callbacks
    broadcast(type: "turn_start") if editor

    spend do |request|
      @request = request
      yield ->(chunk) {
        request.heard(chunk) if chunk
        broadcast_chunk(chunk)
      }
    end

    pending_approvals.each { |question| broadcast(approval_request(question)) }
  rescue RubyLLM::CancelledError
    stopped = true
  ensure
    broadcast(type: "turn_end", stopped: stopped == true, limit: many_steps?, **allowance_shown) if editor
    shown = editor ? {} : allowance_shown
    broadcast(type: "allowance", **shown) if shown.any?
    broadcast(type: "notice", html: %(<div class="text-zinc-500 text-sm" role="status">#{MANY_STEPS}</div>)) if !editor && many_steps?
  end

  # Tool calls answered since the person's last message, in this connection or
  # another, so approvals don't start the count again.
  def steps_so_far
    asked = @chat.messages.where(role: "user").maximum(:id).to_i
    @chat.messages.where(role: "tool").where("id > ?", asked).count
  end

  def many_steps? = @steps.to_i > ::Llm::Configuration.current.agent_max_steps

  # Chunk-by-chunk streaming. Each chunk has .content (text delta). The
  # first chunk starts a streaming bubble; subsequent chunks append.
  # after_message replaces it with the final rendered HTML.
  def broadcast_chunk(chunk)
    return unless chunk&.content.present?

    if @streamed_message_id.nil?
      # The placeholder assistant message ruby_llm created for this reply.
      @streamed_message_id = @chat.messages.order(:id).last&.id
      broadcast(type: "message_start", message_id: @streamed_message_id, role: "assistant")
    end
    broadcast(
      type: "chunk",
      message_id: @streamed_message_id,
      content_delta: chunk.content.to_s
    )
  end

  def pending_approvals
    @chat.pending_questions.select(&:approval?)
  end

  # Declines every pending call with `note`, and runs the tool round so
  # each declined call gets its refusal as its result.
  def decline_pending_approvals(note)
    pending = pending_approvals
    return if pending.empty?

    pending.each do |question|
      @chat.decline(question, note)
      broadcast(type: "approval_decided", tool_call_id: question.id, approved: false)
    end
    # Saving the refusals fires before_message while the newest user message
    # is still the previous one. Leave that broadcast to the message ask saves.
    user_message_broadcast = @user_message_broadcast
    @user_message_broadcast = true
    @chat.run_tools
    @user_message_broadcast = user_message_broadcast
  end

  # Numbers the events that follow from 0. Answering an approval carries on the
  # turn it belongs to.
  def start_turn
    @turn = SecureRandom.hex(4)
    @event_number = -1
  end

  # The team as it is now. What it may use can change while a chat is open.
  def tool_context
    Mcp::Tool::Context.new(user: @chat.user, team: Team.find(@chat.team_id), turn: (@turn if editor))
  end

  # Wire ruby_llm callbacks to ActionCable broadcasts. The before_/after_
  # callbacks add to the list instead of replacing, and the chat record
  # keeps its RubyLLM::Chat for the life of this subscription, so register
  # them once; per-turn state lives in instance variables reset each turn.
  #
  # before_message fires when ruby_llm starts saving a reply: an assistant
  # reply, or the refusals run_tools saves for declined calls. after_message
  # fires once ruby_llm has saved a finished assistant or tool message.
  # before_tool_call/after_tool_result bracket each tool invocation.
  def register_broadcast_callbacks
    return if @broadcast_callbacks_registered
    @broadcast_callbacks_registered = true

    @chat.before_message do
      # Broadcast the user message before the assistant placeholder.
      unless @user_message_broadcast
        user_msg = @chat.messages.where(role: "user").order(:id).last
        broadcast_full_message(user_msg) if user_msg
        @user_message_broadcast = true
      end
    end

    @chat.after_message do |message|
      record = @chat.messages.order(:id).last
      next if record.nil?

      # Skip messages already represented by live events to avoid duplicate
      # renders in the chat panel:
      # - assistant placeholders (empty content, only tool_calls): the live
      #   tool_call event already drew the "→ name(args)" line
      # - tool result messages: the live tool_result event drew "← result"
      role = record.role.to_s
      next if role == "tool"
      next if role == "assistant" && record.content.to_s.strip.empty?

      # Said before a tool call. The editor takes it away again.
      aside = {aside: true} if editor && message.tool_call?
      broadcast(type: "message_end", message_id: record.id, **words(record), **aside.to_h)
      @streamed_message_id = nil
    end

    @chat.before_tool_call do |tool_call|
      @steps += 1
      # A turn can go on for many calls after the team's last cent. This charges
      # the reply that asked for the tool, so its text is needed until then.
      @chat.cancel if !@answering && (@access.overrun? || many_steps?)
      @request&.reply_done
      broadcast(
        type: "tool_call",
        tool_call_id: tool_call.id,
        name: tool_call.name,
        arguments: tool_call.arguments
      )
    end

    @chat.after_tool_result do |result|
      # ruby_llm yields the raw tool return value (string/hash). Format
      # compactly for the UI; the full result is in the saved Message
      # (role: "tool").
      excerpt = result.is_a?(String) ? result : result.to_json
      broadcast(
        type: "tool_result",
        result_excerpt: excerpt.to_s.truncate(200),
        ok: !EmailBlocks::EditorChat.failed?(result)
      )
    end
  end

  def broadcast_full_message(message)
    broadcast(
      type: "message_full",
      message_id: message.id,
      role: message.role,
      **words(message)
    )
  end

  def words(message)
    return {content: EmailBlocks::EditorChat.spoken(message.content)} if editor
    {html: render_message_html(message)}
  end

  def broadcast(payload)
    start_turn if @turn.nil?
    ChatChannel.broadcast_to(self.class.stream_key(@chat), payload.merge(chat_id: @chat.id, turn: @turn, n: @event_number += 1))
  end

  def render_message_html(message)
    ApplicationController.render(
      partial: "account/chats/message",
      locals: {message: message}
    )
  rescue => e
    Rails.logger.warn("[chat] failed to render message partial: #{e.class}: #{e.message}")
    nil
  end

  def render_approval_html(question)
    ApplicationController.render(
      partial: "account/chats/approval",
      locals: {question: question, chat: @chat}
    )
  end

  def system_prompt(ctx)
    <<~PROMPT
      You are an in-app assistant for #{Brand.name}, an AI-native email marketing tool.
      You're helping #{ctx.user.email} on team "#{ctx.team.name}".

      You have tools that mirror the full #{Brand.name} API: list/get/create/update
      subscribers, segments, email templates, campaigns, sender addresses;
      send tests; etc. Plus two LLM tools that wrap the existing
      AI services (draft a campaign, analyze a sent campaign).

      Use tools when the user asks for an action. Don't fabricate data — if you
      don't have it, look it up via a tool first. Be terse; users prefer short
      replies. When you take a destructive action (delete), confirm intent first
      if the user hasn't been explicit. Deletes, brand changes, turning Sequences on or off and
      activating a sequence wait for the user to press Approve in this chat;
      if they decline, don't try the call again unless they ask. You can't send
      or schedule campaigns: when one is ready, tell the user to use the Send
      button on its page.
    PROMPT
  end
end
