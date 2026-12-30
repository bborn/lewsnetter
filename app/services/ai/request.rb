# frozen_string_literal: true

module AI
  # One request to the AI while it runs, however many calls it takes
  # (Allowance#spend).
  class Request
    # About how much text a token is.
    CHARACTERS_PER_TOKEN = 4

    attr_reader :id

    # Work the request starts in other threads sees it too. Once it is over, a
    # thread that lives on doesn't.
    def self.current = Fiber[:ai_request]&.then { |request| request if request.running? }

    def initialize(id:, team:)
      @id = id
      @team_id = team.id
      @characters = 0
    end

    def for?(team) = @team_id == team.id

    def running? = @running == true

    def run
      before = Fiber[:ai_request]
      Fiber[:ai_request] = self
      @running = true
      yield
    ensure
      @running = false
      Fiber[:ai_request] = before
    end

    # Text of the reply that is arriving, tool calls included. Not needed once
    # the provider has said how long the reply was, which it does at the end.
    def heard(chunk)
      return reply_done if @characters.positive? && chunk.tokens&.output
      @characters += chunk.content.to_s.length + chunk.tool_calls.to_h.values.sum { |call| call.arguments.then { |a| a.is_a?(String) ? a : a.to_json }.length }
    end

    # The reply is there, so the provider has said how long it was.
    def reply_done = @characters = 0

    def tokens_heard = @characters / CHARACTERS_PER_TOKEN
  end
end
