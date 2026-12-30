# frozen_string_literal: true

module Chats
  # Runs one reply of the agent, in a job: asks the model, runs the tools it
  # calls, and tells the chat's pages. ruby_llm has the loop and saves every
  # message. After a restart the next run goes on from the last saved step.
  class Runner
    # The worker is stopping, and the next one goes on.
    class HandedOver < StandardError; end
    # Another run has the reply. This one says and saves nothing more.
    class Taken < StandardError; end
    # The person may not use this chat any more.
    class NotAllowed < StandardError; end

    LOOK_EVERY = 1
    MANY_STEPS = "Stopped after many steps. Tell it to carry on if it isn't done."
    TOO_LONG = "Stopped after #{ChatReply::LONGEST.inspect}. Tell it to carry on if it isn't done."
    TOO_OFTEN = "This reply was cut off several times, so it stopped. Look at what is done, then send your message again."
    FAILED = "Sorry, that turn errored."

    def initialize(reply, stopping: -> { false })
      @reply = reply
      @stopping = stopping
    end

    # Returns :held when another run has the reply, :handed_over when a new job
    # has to go on with it, or :over.
    def call
      return :held unless @reply.claim

      @chat = @reply.chat
      @events = Events.new(@chat, turn: @reply.turn)
      raise NotAllowed unless @chat.open_to?(@reply.user_id)

      @access = AI::Access.new(Team.find(@reply.team_id))
      return cut_short if @reply.stopped
      return cut_short(TOO_OFTEN) if @reply.worn_out?
      return cut_short(TOO_LONG) if @reply.too_long?

      answer
    rescue HandedOver
      @reply.release
      :handed_over
    rescue Taken
      :held
    rescue NotAllowed
      @reply.finish
      :over
    rescue => error
      failed(error)
    end

    private

    def editor
      @editor ||= EmailBlocks::EditorChat.new(@chat) if @chat.campaign_id
    end

    def answer
      @chat = Setup.ready(@chat, @access)
      calls = OpenCalls.any?(@chat)
      # A call somebody said yes to still runs without any AI left. Asking the
      # model is another matter.
      why = @access.refusal unless calls && @access.key != :team
      return cut_short(why, stopped: false) if why

      give_tools
      listen
      start
      stopped = false
      begin
        @access.spend("chat", id: "chat-#{@chat.id}-#{@reply.message_id}") { |request| talk(request, calls) }
      rescue RubyLLM::CancelledError
        stopped = true
      end
      tell(TOO_LONG) if @late
      finish(stopped: stopped)
    end

    def talk(request, calls)
      @request = request
      if calls
        @answering = true
        @chat.run_tools
        @answering = false
        raise Taken unless @reply.hold
        raise RubyLLM::CancelledError if waiting.empty? && (many_steps? || @access.refusal)
      end
      # ruby_llm does nothing for a chat that runs somewhere else.
      if @chat.running?
        @reply.release
        raise Taken
      end

      @chat.complete do |chunk|
        next if chunk.nil?

        request.heard(chunk)
        next if @stopped

        begin
          look
        rescue RubyLLM::CancelledError
          # ruby_llm keeps the words so far when it stops by itself, and loses
          # them when this block raises.
          @stopped = true
          next @chat.to_llm.cancel
        end
        stream(chunk)
      end
      raise Taken unless @reply.hold
    end

    def give_tools
      context = Mcp::Tool::Context.new(user: User.find(@reply.user_id), team: Team.find(@reply.team_id), turn: (@reply.turn if editor))
      again = calls_to_ask_about
      tools = editor ? editor.tools(context, again: again) : ToolAdapter.adapt_all(context: context, again: again)

      # Every request repeats the tools, the instructions and the conversation so
      # far. The provider keeps them for some minutes, and reading them back costs
      # a tenth. The mark on the instructions covers the tools too; with_caching
      # moves a second one along with the conversation.
      @chat.with_instructions(editor ? EmailBlocks::EditorChat::INSTRUCTIONS : instructions(context), cache_until_here: true)
      @chat.with_caching
      @chat.with_tools(*tools) if tools.any?
    end

    # A call that was cut off may have changed something. ruby_llm doesn't run it
    # again and tells the model, but the model can ask for the same once more.
    # For the rest of the reply, that tool waits for a Yes.
    def calls_to_ask_about
      open = OpenCalls.rows(@chat).to_a
      cut_off = open.select { |call| call.claimed_until && call.claimed_until <= Time.current }
      said = @chat.messages.reorder(nil).where(role: "tool").where("messages.id > ?", @reply.message_id)
        .where("content LIKE ?", "%#{RubyLLM::MCP::Outages::PARTLY_RUN}%").select(:id)
      names = cut_off.map(&:name) | RubyLLM::ActiveRecord::ToolCall.where(result_type: "Message", result_id: said).distinct.pluck(:name)
      changing = names - Mcp::Tool::Loader.load_all.select(&:read_only?).map(&:tool_name)
      ids = cut_off.map(&:tool_call_id)

      open.each do |call|
        next if call.approval || changing.exclude?(call.name) || call.tool_call_id.in?(ids)
        call.update_columns(approval: "pending")
      end
      ->(call) { call.present? && changing.include?(call.name) && ids.exclude?(call.id) }
    end

    def listen
      @steps = @chat.messages.where(role: "tool").where("messages.id > ?", @reply.message_id).count

      @chat.before_request do |payload|
        look(now: true)
        payload
      end

      # Once a finished message is saved.
      @chat.after_message do |message|
        # A result is saved now, so this is a safe place to stop.
        next look(now: true) if message.role == :tool

        record = @chat.messages.order(:id).last
        next if record.nil?

        # The live events drew the calls already.
        next if record.role.to_s == "assistant" && record.content.to_s.strip.empty?

        # Said before a tool call. The editor takes it away again.
        aside = {aside: true} if editor && message.tool_call?
        @events << {type: "message_end", message_id: record.id, **@events.shown(record), **aside.to_h}
        @message_id = nil
      end

      @chat.before_tool_call do |call|
        look(now: true)
        @steps += 1
        # A turn can go on for many calls after the team's last cent. This charges
        # the reply that asked for the tool, so its text is needed until then.
        @chat.cancel if !@answering && (@access.overrun? || many_steps?)
        @request.reply_done
        @events << {type: "tool_call", tool_call_id: call.id, name: call.name, arguments: call.arguments}
      end

      # ruby_llm saves the result after this. An error in here would lose what
      # the tool did, so there is none.
      @chat.after_tool_result do |result|
        # A worker that woke up in here finds out when ruby_llm saves the result.
        next unless @reply.hold

        # The raw value the tool returned. The whole of it is in the saved message.
        excerpt = result.is_a?(String) ? result : result.to_json
        @events << {type: "tool_result", result_excerpt: excerpt.to_s.truncate(200), ok: !EmailBlocks::EditorChat.failed?(result)}
      rescue => e
        Rails.logger.error("[chat] couldn't show a result: #{e.class}")
      end
    end

    # Whether to go on. Asked as words arrive, before each step, and never
    # between what a tool did and saving it.
    def look(now: false)
      time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return if !now && @looked && time - @looked < LOOK_EVERY

      @looked = time
      stopped = @reply.stopped_now
      raise Taken if stopped.nil?
      raise NotAllowed unless @chat.open_to?(@reply.user_id)
      raise RubyLLM::CancelledError if stopped || (@late = @reply.too_long?)
      raise HandedOver if @stopping.call
    end

    def stream(chunk)
      return if chunk.content.blank?

      if @message_id.nil?
        # The empty message ruby_llm made for this reply.
        @message_id = @chat.messages.order(:id).last&.id
        @events << {type: "message_start", message_id: @message_id, role: "assistant"}
      end
      @events.words(@message_id, chunk.content.to_s)
    end

    def start
      # Half a sentence of the run before goes. `again` alone tells the main chat.
      again = {again: true} if @reply.restarted?
      if editor
        @events << {type: "turn_start", **again.to_h}
      elsif again
        @events << {type: "again"}
      end
    end

    def many_steps? = @steps.to_i > ::Llm::Configuration.current.agent_max_steps

    def waiting = @chat.pending_questions.select(&:approval?)

    # Ends the reply without asking the model. What waits or was allowed but
    # didn't start never runs.
    def cut_short(words = nil, stopped: words.nil?)
      # Stop leaves this behind when the worker had just died, and ruby_llm
      # would stop at it below.
      Chat.where(id: @chat.id).update_all(cancelled: false)
      if OpenCalls.any?(@chat)
        @chat = Setup.ready(@chat, @access)
        OpenCalls.close(@chat, ChatChannel::STOPPED_NOTE).each { |id| @events << {type: "approval_decided", tool_call_id: id, approved: false} }
      end
      tell(words) if words
      finish(stopped: stopped)
    end

    def tell(words)
      raise Taken unless @reply.hold

      @events << @events.message(@chat.messages.create!(role: "assistant", content: words))
    end

    def failed(error)
      # What an error says can repeat the conversation or the key.
      Rails.logger.error("[chat] turn failed: #{error.class}\n#{Array(error.backtrace).first(8).join("\n")}")
      tell(@access&.explain(error) || FAILED)
      finish
    rescue Taken
      :held
    end

    # The place is free before the page hears of it, so the next message fits.
    def finish(stopped: false)
      return :held unless @reply.finish

      waiting.each { |question| @events << @events.approval_request(question) }
      left = @events.allowance
      if editor
        @events << {type: "turn_end", stopped: stopped, limit: many_steps?, **left}
      else
        @events << {type: "allowance", **left} if left.any?
        @events << {type: "notice", html: %(<div class="text-zinc-500 text-sm" role="status">#{MANY_STEPS}</div>)} if many_steps?
      end
      :over
    end

    def instructions(context)
      <<~PROMPT
        You are an in-app assistant for #{Brand.name}, an AI-native email marketing tool.
        You're helping #{context.user.email} on team "#{context.team.name}".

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
end
