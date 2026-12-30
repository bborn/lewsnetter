# frozen_string_literal: true

# ActionCable channel for the in-app agent chat.
#
# Subscribe with chat_id; client `perform("send_message", {content})` saves the
# message and gives it to a job (ChatReplyJob), which runs the reply and
# broadcasts it as it comes (Chats::Runner).
#
# A call to a tool that declares requires_approval pauses the turn. The
# panel shows it with Approve and Decline, which `perform("approve" |
# "decline", {tool_call_id})` answer; another job then carries on. The
# decision lives on the tool call row, so a reload still shows the call.
#
# The chat here never has the agent's tools, so nothing in this process can run
# one.
#
# Event payloads (all carry `type` and `chat_id`):
#   {type: "message_full",   message_id, role, html}                  — a whole message: the person's, or ours
#   {type: "message_gone",   message_id}                              — it couldn't be passed on, so it isn't saved
#   {type: "message_start",  message_id, role}                        — empty bubble appears
#   {type: "chunk",          message_id, content_delta}               — append text to bubble
#   {type: "message_end",    message_id, html}                        — replace bubble with final rendered HTML (markdown formatted)
#                                                                       (`aside` in the editor: it was said before a tool call)
#   {type: "tool_call",      tool_call_id, name, arguments}           — "→ Calling foo({...})"
#   {type: "tool_result",    tool_call_id, name, result_excerpt}      — "← result"
#   {type: "approval_request",  tool_call_id, html}                   — Approve/Decline card
#   {type: "approval_decided",  tool_call_id, approved}               — the card's buttons go
#   {type: "turn_start",     again}                                   — editor chats only
#   {type: "again"}                                                   — other chats: the reply was cut off and goes on, so half a sentence goes
#                                                                       (`again` with turn_start in the editor)
#   {type: "turn_end",       stopped, limit, allowance}               — editor chats only
#   {type: "waiting",        message}                                 — editor chats only: no worker has taken it yet
#   {type: "notice",         html}                                    — why the turn stopped, or doesn't start
#   {type: "allowance",      html}                                    — the panel's line about what is left (AI::Allowance)
#   {type: "error",          html, message, content}                  — the message wasn't taken; content goes back in the box
#
# A chat about an email (EmailBlocks::EditorChat) runs the same way in the
# email editor, which draws the conversation itself. It gets plain text
# (`content`, `summary`) in place of the `html`, and `ok` with each tool_result.
# Chats::Events says how events are kept in order.
class ChatChannel < ApplicationCable::Channel
  # What the model gets in place of the result of a call that never ran.
  DECLINED_NOTE = "The user declined this call, so it did not run."
  MOVED_ON_NOTE = "The user sent a new message instead of approving this call, so it did not run."
  STOPPED_NOTE = "The user stopped the reply before this call started, so it did not run."
  NOT_RUN = [DECLINED_NOTE, MOVED_ON_NOTE, STOPPED_NOTE].freeze

  MAX_LENGTH = 8_000
  TOO_LONG = "That message is too long. Keep it under #{MAX_LENGTH.to_fs(:delimited)} characters."
  NOT_CONFIGURED = "LLM not configured. Set credentials.llm.api_key (or ANTHROPIC_API_KEY) and restart."
  NOT_STARTED = "That couldn't be started. Try again in a moment."
  BUSY = {
    chat: "This chat is still working on the last message. Wait for it to finish, then send this again.",
    person: "You already have #{ChatReply::PER_PERSON} chats working on something. Wait for one to finish, then send this again.",
    team: "Your team already has #{ChatReply::PER_TEAM} chats working on something. Wait for one to finish, then send this again.",
    everyone: "The agent is busy right now. Try again in a minute."
  }.freeze
  # Seconds until somebody hears that nothing has started.
  PATIENCE = 20
  NO_WORKER = "This hasn't started yet. It will once the app's background worker takes it. If you run this app yourself, check that the worker is up."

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
    return reject unless chat&.open_to?(current_user.id)

    @chat = chat
    stream_for self.class.stream_key(chat)
  end

  def send_message(data)
    return unless still_authorized?

    content = data["content"].to_s
    return if content.blank?
    return refuse(TOO_LONG, content) if content.length > MAX_LENGTH

    access = AI::Access.new(Team.find(@chat.team_id))
    if (why = access.refusal)
      refuse(why, content)
      return transmit({type: "allowance", **events.allowance})
    end
    return not_configured(content) unless access.usable?

    reply = ChatReply.take(@chat)
    return refuse(BUSY.fetch(reply), content) if reply.is_a?(Symbol)

    ask(reply, content, access, data)
  rescue => e
    # What an error says can repeat the message.
    Rails.logger.error("[chat] message not taken: #{e.class}\n#{Array(e.backtrace).first(8).join("\n")}")
    refuse(NOT_STARTED, content)
  end

  # Stops the reply that waits or runs, whoever started it and wherever it runs.
  # What it already changed stays. A running one stops at the next word it
  # writes, the next step it takes or the next time it tries a provider that
  # doesn't answer.
  def stop
    return unless still_authorized?

    reply = ChatReply.find_by(chat_id: @chat.id)
    reply&.update_columns(stopped: true)
    # ruby_llm looks at this one, also in a web process from before replies were
    # jobs. Only on a chat that runs, or it would stop the next reply.
    Chat.where(id: @chat.id, claimed_until: Time.current..).update_all(cancelled: true)
    # Ends it here when nobody has it, or whoever had it died.
    Chats::Runner.new(reply).call if reply
  rescue ActiveRecord::RecordNotFound
    # It ended by itself.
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

  # A subscription lives as long as the socket, so the check in
  # #subscribed goes stale once the user leaves the team. The chat is read
  # again too: its messages come from other processes.
  def still_authorized?
    @chat = Chat.find_by(id: @chat.id) if @chat
    return true if @chat&.open_to?(current_user.id)

    stop_all_streams
    @chat = nil
    false
  end

  def events(turn: nil) = Chats::Events.new(@chat, turn: turn)

  def not_configured(content)
    [["user", content], ["assistant", NOT_CONFIGURED]].each do |role, words|
      events.say(events.message(@chat.messages.create!(role: role, content: words)))
    end
  end

  # Saves what the person said and makes the job that answers it. The two are in
  # different databases, so what can't be passed on is taken back.
  def ask(reply, content, access, data)
    @chat = Chats::Setup.ready(@chat, access)
    # ruby_llm takes no new message while a call waits for an answer, so
    # treat the message as the user moving on.
    Chats::OpenCalls.close(@chat, MOVED_ON_NOTE).each { |id| events.say(type: "approval_decided", tool_call_id: id, approved: false) }
    @chat.ask_later(with_the_email(content, data))
    message = @chat.messages.reorder(nil).where(role: "user").order(:id).last
    reply.update!(message: message)
    events(turn: reply.turn).say(events.message(message))
    start(reply)
  rescue
    if message
      message.destroy
      events.say(type: "message_gone", message_id: message.id)
    end
    ChatReply.where(id: reply.id).delete_all
    raise
  end

  def with_the_email(content, data)
    return content unless @chat.campaign_id

    context = Mcp::Tool::Context.new(user: @chat.user, team: Team.find(@chat.team_id))
    EmailBlocks::EditorChat.new(@chat).request(content, selected: data["selected"], line: data["line"], undone: data["undone"], context: context)
  end

  def start(reply)
    ChatReplyJob.perform_later(reply.id) || raise(ActiveJob::EnqueueError)
    return unless ChatReply.exists?(id: reply.id)

    told = events(turn: reply.turn)
    Concurrent::ScheduledTask.execute(PATIENCE) do
      Rails.application.executor.wrap { nobody_took(told) if ChatReply.exists?(id: reply.id, started_at: nil) }
    end
  end

  def nobody_took(told)
    return told.say(type: "waiting", message: NO_WORKER) if told.editor?
    told.say(type: "notice", html: %(<div class="text-zinc-500 text-sm" role="status">#{ERB::Util.html_escape(NO_WORKER)}</div>))
  end

  # Only this page hears of it, and gets the message back to send again.
  def refuse(why, content = nil)
    transmit({type: "error", message: why, content: content&.first(MAX_LENGTH * 2), html: %(<div class="text-rose-700 text-sm" role="alert">#{ERB::Util.html_escape(why)}</div>)})
  end

  # Records the user's answer to one pending call and has a job carry the turn
  # on. The tool's ability is checked again when the call runs (Base#invoke).
  def decide(data, approved:, &answer)
    return unless still_authorized?

    id = data["tool_call_id"].to_s
    question = pending(id)
    # Already answered, e.g. by a second click or in another tab.
    return if question.nil?

    # A key of their own that can't be read runs nothing, so they can answer again.
    access = AI::Access.new(Team.find(@chat.team_id))
    return not_answered(question, access.refusal) if access.key == :team && access.refusal

    # The place, and the answer, or neither.
    @chat = Chats::Setup.ready(@chat, access)
    reply = ChatReply.transaction do
      took = ChatReply.take(@chat, message: @chat.messages.reorder(nil).where(role: "user").order(:id).last)
      next took if took.is_a?(Symbol)
      raise ActiveRecord::Rollback if pending(id).nil?

      answer.call(question)
      took
    end
    return if reply.nil?
    return (not_answered(question, BUSY.fetch(reply)) if pending(id)) if reply.is_a?(Symbol)

    events(turn: reply.turn).say(type: "approval_decided", tool_call_id: id, approved: approved)
    begin
      start(reply)
    rescue => e
      Rails.logger.error("[chat] answer not passed on: #{e.class}")
      ChatReply.transaction do
        RubyLLM::ActiveRecord::ToolCall.where(tool_call_id: id, result_id: nil).update_all(approval: "pending")
        ChatReply.where(id: reply.id).delete_all
      end
      not_answered(question, NOT_STARTED)
    end
  end

  def pending(id) = @chat.pending_questions.select(&:approval?).find { |question| question.id == id }

  def not_answered(question, why)
    refuse(why)
    # The page took the buttons away when one was pressed.
    transmit(events.approval_request(question))
  end
end
