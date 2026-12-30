# Stands where the network is: every request RubyLLM is about to send lands
# here, with its final address and headers, and gets an answer like Anthropic's.
# Nothing leaves the machine.
module AnthropicWire
  Sent = Data.define(:url, :headers, :body) do
    def host = url.host
    def key = headers["x-api-key"]
  end

  # `answer` takes a Sent and returns [status, body].
  class << self
    attr_accessor :answer
    def sent = @sent ||= Queue.new
    def all = Array.new(sent.size) { sent.pop }.each { |one| sent << one }
  end

  class Adapter < Faraday::Adapter
    def call(env)
      super
      body = env.body.is_a?(String) ? JSON.parse(env.body) : {}
      request = Sent.new(url: env.url.dup, headers: env.request_headers.to_h, body: body)
      AnthropicWire.sent << request
      status, reply = AnthropicWire.answer.call(request)
      if status == 200 && body["stream"]
        headers = {"content-type" => "text/event-stream"}
        stream = AnthropicWire.events(reply)
        env.status = status
        env.response_headers = Faraday::Utils::Headers.new(headers)
        env.request.on_data.call(stream, stream.bytesize, env)
        save_response(env, status, "", headers)
      else
        save_response(env, status, reply.to_json, {"content-type" => "application/json"})
      end
      @app.call(env)
    end
  end
  Faraday::Adapter.register_middleware(anthropic_wire: Adapter)

  module_function

  def events(message)
    parts = [["message_start", {message: message.merge(content: [], stop_reason: nil)}]]
    message[:content].each_with_index do |block, i|
      tool = block[:type] == "tool_use"
      parts << ["content_block_start", {index: i, content_block: tool ? block.merge(input: {}) : {type: "text", text: ""}}]
      parts << ["content_block_delta", {index: i, delta: tool ? {type: "input_json_delta", partial_json: block[:input].to_json} : {type: "text_delta", text: block[:text]}}]
      parts << ["content_block_stop", {index: i}]
    end
    parts << ["message_delta", {delta: {stop_reason: message[:stop_reason]}, usage: {output_tokens: 5}}]
    parts << ["message_stop", {}]
    parts.map { |type, data| "event: #{type}\ndata: #{{type: type, **data}.to_json}\n\n" }.join
  end

  def self.included(base)
    base.setup do
      @adapter_before = RubyLLM.config.faraday_adapter
      RubyLLM.config.faraday_adapter = :anthropic_wire
      AnthropicWire.sent.clear
      AnthropicWire.answer = ->(_) { says("Fine.") }
    end
    base.teardown { RubyLLM.config.faraday_adapter = @adapter_before }
  end

  def on_wire = AnthropicWire.all

  def anthropic(&answer) = AnthropicWire.answer = answer

  def says(text, *calls)
    [200, {id: "msg_#{SecureRandom.hex(4)}", type: "message", role: "assistant", model: "claude-sonnet-4-6",
           content: [({type: "text", text: text} if text), *calls].compact, stop_reason: calls.any? ? "tool_use" : "end_turn", usage: {input_tokens: 10, output_tokens: 5}}]
  end

  def calls(name, **input) = says(nil, {type: "tool_use", id: "toolu_#{SecureRandom.hex(4)}", name: name.to_s, input: input})

  def refuses(status, type, message) = [status, {type: "error", error: {type: type, message: message}}]

  # Saves a key without asking anybody.
  def own_key(team, value = "sk-ant-api03-#{"t" * 20}#{team.id}")
    AI::Key.create!(team: team, api_key: value, saved_at: Time.current)
    value
  end
end
