# frozen_string_literal: true

module Chats
  # What the pages of a chat hear while the agent works. ChatChannel lists the
  # events.
  #
  # Action Cable delivers broadcasts on several threads, so events can overtake
  # each other. Those of a run carry its `turn`, when the `run` began, and their
  # place in it, `n`. The page puts them in order and leaves out what comes from
  # an earlier run (app/javascript/chat_events.js).
  class Events
    # Words go out in groups. Each event is a row in the database.
    PAUSE = 0.1

    def initialize(chat, turn: nil)
      @chat = chat
      @turn = turn
      @run = (Time.current.to_f * 1000).to_i
      @number = -1
      @words = +""
      @sent_at = 0
    end

    def editor? = @chat.campaign_id.present?

    # One that doesn't belong to a run.
    def say(payload) = broadcast(payload.merge(turn: @turn).compact)

    def <<(payload)
      flush
      number(payload)
    end

    def words(message_id, text)
      @message_id = message_id
      @words << text
      flush if clock - @sent_at >= PAUSE
    end

    def flush
      return if @words.empty?

      text, @words = @words, +""
      @sent_at = clock
      number(type: "chunk", message_id: @message_id, content_delta: text)
    end

    def message(message) = {type: "message_full", message_id: message.id, role: message.role, **shown(message)}

    def shown(message)
      return {content: EmailBlocks::EditorChat.spoken(message.content)} if editor?
      {html: render("message", message: message)}
    end

    def approval_request(question)
      shown = if editor?
        context = Mcp::Tool::Context.new(user: @chat.user, team: Team.find(@chat.team_id))
        {summary: ToolAdapter.approval_summary(question.tool_call, context: context)}
      else
        {html: render("approval", question: question, chat: @chat)}
      end
      {type: "approval_request", tool_call_id: question.id, **shown}
    end

    # What the page says about what is left. Empty when there is no limit.
    def allowance
      now = AI::Access.new(Team.find(@chat.team_id))
      return {} unless now.limited?
      return {allowance: now.notice} if editor?

      {html: render("allowance", notice: now.notice)}
    rescue => e
      Rails.logger.error("[chat] couldn't say what is left: #{e.class}")
      {}
    end

    private

    def number(payload) = broadcast(payload.merge(turn: @turn, run: @run, n: @number += 1))

    def broadcast(payload)
      ChatChannel.broadcast_to(ChatChannel.stream_key(@chat), payload.merge(chat_id: @chat.id))
    end

    def render(partial, **locals) = ApplicationController.render(partial: "account/chats/#{partial}", locals: locals)

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
