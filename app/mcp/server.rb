# frozen_string_literal: true

require "fast_mcp"

module Mcp
  # Builds a singleton FastMcp::Server with all Mcp::Tool::Base descendants
  # registered. `rack_app` returns a Rack-callable mounted at /mcp by
  # config/routes.rb. Per-request, the user + team set by DoorkeeperAuth
  # are read from the env and packaged into an Mcp::Tool::Context that's
  # handed to each tool invocation.
  #
  # FastMcp 1.6 API notes (discovered from gem source):
  #
  # - FastMcp::Server.new(name:, version:, logger:) — kwargs as expected.
  # - register_tool(klass) accepts a **class** (not an instance). The class must
  #   respond to .tool_name, .description, .input_schema_to_json, and expose a
  #   #call(**args) instance method. So we dynamically build a FastMcp::Tool
  #   subclass for each Mcp::Tool::Base descendant.
  # - For Rack, server.start_rack(downstream_app, options) returns a
  #   RackTransport (Rack middleware). We pass a 404 stub as the downstream app
  #   so the transport handles /mcp/* requests and falls through to the stub for
  #   everything else (which never happens when mounted in Rails routes).
  # - RackTransport defaults to localhost_only: true. We disable that here
  #   because our DoorkeeperAuth middleware handles auth; the transport is
  #   mounted behind it.
  # - Context threading: FastMcp's server calls tool_instance.call(**args) on
  #   an instance that was constructed before our wrapper can inject context.
  #   We use Thread.current[:mcp_context] (set per-request in rack_app) to
  #   pass the Mcp::Tool::Context into each delegating call. This is safe under
  #   Puma (one thread per request).
  #
  # Transport note: FastMcp's RackTransport is SSE-oriented — responses are
  # broadcast back over the SSE stream, not returned from the HTTP POST body.
  # SyncTransport overrides send_message to capture the response in
  # Thread.current[:mcp_last_response] so that the messages endpoint can
  # return it synchronously in the HTTP response body. This enables both
  # standard MCP clients (using SSE + /mcp/messages) and simple JSON-RPC-
  # over-HTTP clients (POST to /mcp/messages, read body directly).
  module Server
    # A thin subclass of FastMcp's RackTransport that stores each outbound
    # JSON-RPC response in Thread.current[:mcp_last_response] in addition to
    # (or instead of) broadcasting it over any open SSE streams.  The messages
    # endpoint's `process_json_request_with_server` uses the return value of
    # `server.handle_request`, which in turn returns whatever `send_message`
    # returns.  By returning [json_string] here we satisfy the Rack body
    # contract and make the HTTP response body non-empty.
    #
    # FastMcp's own send_message writes every response to every open SSE
    # stream, whoever opened it (yjacquin/fast-mcp#40). Here each stream
    # records the token that opened it, and a response goes only to that
    # token's streams.
    class SyncTransport < FastMcp::Transports::RackTransport
      def register_sse_client(client_id, stream, mutex = nil)
        owner = sse_owner
        super
        @sse_clients_mutex.synchronize { @sse_clients[client_id]&.store(:owner, owner) }
      end

      def send_message(message)
        json_message = message.is_a?(String) ? message : JSON.generate(message)
        Thread.current[:mcp_last_response] = [json_message]
        write_to_own_streams(json_message)
        # Return a Rack-body-compatible array so handle_request's caller can
        # use it directly as the HTTP response body.
        [json_message]
      end

      private

      # FastMcp answers every POST with 200 and a JSON content type. The
      # Streamable HTTP transport wants 202 and no body for a notification or
      # a response, and strict clients (Codex) drop the connection otherwise.
      def process_json_request_with_server(request, server)
        message = parse_message(request)
        status, headers, body = super
        return [status, headers, body] unless Server.expects_no_reply?(message)

        [202, {}, []]
      end

      def parse_message(request)
        body = request.body.read
        # A Rack 3 input can only be read once, and the gem reads it next.
        request.env["rack.input"] = StringIO.new(body)
        JSON.parse(body)
      rescue JSON::ParserError
        nil
      end

      # FastMcp answers an error that escapes request handling with the
      # exception's message. Log it and send a generic one instead.
      def handle_internal_error(error)
        Server.log_internal_error("transport", error)
        json_rpc_error_response(500, -32_603, Server::GENERIC_ERROR)
      end

      # A stream belongs to the access token that opened it, so it only ever
      # carries results for requests made with that same token: not another
      # token's scopes, and nothing once the token stops authenticating.
      def sse_owner
        Thread.current[:mcp_token_id]
      end

      # FastMcp treats a known client_id as a reconnect and closes the old
      # stream. Only the stream's own token may do that; anyone else gets a
      # fresh id instead of knocking the owner off.
      def extract_client_id(env)
        request = Rack::Request.new(env)
        requested = request.params["client_id"] || env["HTTP_LAST_EVENT_ID"] || env["HTTP_X_CLIENT_ID"]
        existing = requested && @sse_clients_mutex.synchronize { @sse_clients[requested] }
        return SecureRandom.uuid if existing && existing[:owner] != sse_owner

        super
      end

      # Writes happen outside the registry lock so one slow stream can't
      # hold up every other request.
      def write_to_own_streams(json_message)
        owner = sse_owner
        return if owner.nil?

        clients = @sse_clients_mutex.synchronize { @sse_clients.select { |_, client| client[:owner] == owner }.to_a }
        disconnected = clients.filter_map do |client_id, client|
          client[:mutex].synchronize do
            client[:stream].write("data: #{json_message}\n\n")
            client[:stream].flush if client[:stream].respond_to?(:flush)
          end
          nil
        rescue IOError, SystemCallError => e
          @logger.info("Client #{client_id} disconnected: #{e.message}")
          client_id
        end
        disconnected.each { |client_id| unregister_sse_client(client_id) }
      end
    end

    GENERIC_ERROR = "Internal error. It has been logged."

    # FastMcp answers an exception it rescues itself with its message and
    # full Ruby backtrace (file paths, gem versions, line numbers). Our tool
    # wrapper covers errors raised inside a tool's `call`; this covers the
    # rest: malformed JSON-RPC shapes, resource handlers, anything the gem
    # rescues in handle_request. Prepended on the server instance, so it
    # holds up when the gem is updated.
    module ErrorBoundary
      INTERNAL_PREFIX = "Internal error: "

      # The gem's handle_request rescue is the only caller that sends this
      # code with this prefix, and it appends the backtrace.
      def send_error(code, message, id = nil)
        if code == -32_600 && message.to_s.start_with?(INTERNAL_PREFIX)
          Server.log_internal_error("request", message.to_s.lines.first(11).join)
          message = GENERIC_ERROR
        end
        super
      end

      # A notification gets no answer, not even "Method not found". The gem
      # knows only notifications/initialized and would send that error, to
      # the client's open streams too. The rest (cancelled, progress,
      # roots/list_changed) are about things this server doesn't do.
      def handle_request(json_str, **)
        message = begin
          JSON.parse(json_str)
        rescue JSON::ParserError, TypeError
          nil
        end
        return if Server.expects_no_reply?(message) && message["method"] != "notifications/initialized"

        super
      end

      # Lists only the tools this team has.
      def send_result(result, id, **)
        if result.key?(:tools)
          hidden = Mcp::Tool::Loader.load_all.reject { it.available_to?(Thread.current[:mcp_context].team) }.map(&:tool_name)
          result = result.merge(tools: result[:tools].reject { it[:name].in?(hidden) })
        end
        super
      end

      # `arguments` must be an object; the gem calls symbolize_keys on it and
      # would otherwise raise and answer with a backtrace.
      def handle_tools_call(params, headers, id)
        arguments = params["arguments"]
        unless arguments.nil? || arguments.is_a?(Hash)
          return send_error(-32_602, "Invalid params: arguments must be an object", id)
        end

        super
      end
    end

    module_function

    # Notifications (no id), and the client's responses to our own requests
    # (the pings on an open stream).
    def expects_no_reply?(message)
      return false unless message.is_a?(Hash) && message["jsonrpc"] == "2.0"
      return !message.key?("id") && message["method"].to_s.start_with?("notifications/") if message.key?("method")

      message.key?("result") || message.key?("error")
    end

    def log_internal_error(where, error)
      detail = if error.is_a?(Exception)
        "#{error.class}: #{error.message}\n#{Array(error.backtrace).first(10).join("\n")}"
      else
        error
      end
      Rails.logger.error("[mcp] #{where} failed: #{detail}")
    end

    def instance
      @instance ||= build
    end

    # Returns a Rack-callable suitable for `mount` in config/routes.rb.
    # Sets Thread.current[:mcp_context] before each request so tool
    # handlers can read it, and clears it in an ensure block.
    def rack_app
      @rack_app ||= begin
        # Build a minimal 404 stub for requests the transport doesn't handle.
        not_found = ->(_env) { [404, {"Content-Type" => "text/plain"}, ["Not Found"]] }

        transport = instance.start_rack(not_found,
          transport: SyncTransport,
          path_prefix: "/mcp",
          localhost_only: false,
          allowed_origins: [],
          logger: Rails.logger)

        lambda do |env|
          Thread.current[:mcp_context] = Mcp::Tool::Context.new(
            user: env.fetch("mcp.user"),
            team: env.fetch("mcp.team"),
            scopes: env.fetch("mcp.scopes")
          )
          Thread.current[:mcp_token_id] = env.fetch("mcp.token_id")
          transport.call(env)
        ensure
          Thread.current[:mcp_context] = nil
          Thread.current[:mcp_token_id] = nil
          Thread.current[:mcp_last_response] = nil
        end
      end
    end

    def build
      server = FastMcp::Server.new(name: Brand.mcp_server_name, version: "0.1.0", logger: Rails.logger)
      server.singleton_class.prepend(ErrorBoundary)
      Mcp::Tool::Loader.load_all.each do |tool_class|
        server.register_tool(wrap(tool_class))
      end
      Mcp::Skill::Loader.load_all.each do |skill|
        server.register_resource(wrap_skill(skill))
      end
      server
    end

    # Dynamically creates a FastMcp::Tool subclass that:
    #   - copies .tool_name, .description, and a simple JSON schema from our DSL
    #   - delegates #call(**args) back to our Mcp::Tool::Base subclass,
    #     supplying the per-request context from Thread.current
    def wrap(tool_class)
      our_tool = tool_class

      schema = our_tool._arguments_schema || {type: "object", properties: {}}

      Class.new(FastMcp::Tool) do
        # Class-level DSL
        tool_name our_tool._tool_name
        description our_tool._description
        annotations Server.tool_annotations(our_tool)

        # Provide a compatible input_schema_to_json so handle_tools_list
        # in the server serialises correctly. We bypass the Dry::Schema
        # machinery and return the raw hash our DSL carries.
        define_singleton_method(:input_schema_to_json) { schema }

        # FastMcp checks this before #call and answers a refusal with a
        # JSON-RPC "Unauthorized" error, so the tool never runs.
        authorize { Thread.current[:mcp_context]&.may_call?(our_tool) || false }

        # Override input_schema with a no-op Dry schema that always passes,
        # because our Mcp::Tool::Base#invoke does its own JSON-Schema validation.
        define_singleton_method(:input_schema) do
          @_passthrough_schema ||= Dry::Schema.JSON
        end

        # The server calls tool_instance.call(**symbolized_args). Our tools
        # look up arguments by STRING key (matches the JSON-RPC wire format),
        # so we deep-stringify here. Without this, every tool that uses an
        # argument value (anything beyond `arguments.key?(...)`) sees nil.
        #
        # FastMcp wraps whatever we return as `{type: "text", text: <result>.to_s}`,
        # so we JSON-encode non-strings — otherwise a Hash returned from our
        # tool ends up serialized as Ruby `{:id=>1, ...}` notation, which is
        # unparseable by external MCP clients.
        # The gem answers anything these raise with the message and backtrace;
        # only InvalidArgumentsError is meant for the caller.
        define_method(:authorized?) do |**args|
          super(**args)
        rescue FastMcp::Tool::InvalidArgumentsError
          raise
        rescue => e
          Server.log_internal_error("tool=#{our_tool._tool_name} authorize", e)
          false
        end

        define_method(:call_with_schema_validation!) do |**args|
          super(**args)
        rescue FastMcp::Tool::InvalidArgumentsError
          raise
        rescue => e
          [Server.tool_error(e, tool_name: our_tool._tool_name), _meta]
        end

        define_method(:call) do |**args|
          ctx = Thread.current[:mcp_context]
          raise "missing per-request MCP context" if ctx.nil?

          string_args = args.transform_keys(&:to_s)
          result = Mcp::Telemetry.around(tool_name: our_tool._tool_name, team_id: ctx.team.id) do
            our_tool.new.invoke(arguments: string_args, context: ctx)
          end
          result.is_a?(String) ? result : JSON.generate(result)
        rescue => e
          # FastMcp answers any exception with its message and full backtrace.
          Server.tool_error(e, tool_name: our_tool._tool_name)
        end
      end
    end

    # MCP's tool annotations, which hosts use to decide which calls to
    # confirm with the person. They are hints, not a check: Base#invoke
    # still authorizes every call. A write that declares nothing gets no
    # destructiveHint, which the spec reads as possibly destructive.
    def tool_annotations(tool_class)
      return {read_only_hint: true} if tool_class.read_only?

      hints = {read_only_hint: false}
      hints[:destructive_hint] = true if tool_class.destructive?
      hints
    end

    def tool_error(error, tool_name:)
      {content: [{type: "text", text: tool_error_message(error, tool_name: tool_name)}], isError: true}
    end

    # What a caller sees when a tool raises; Chats::ToolAdapter hands the
    # in-app agent the same text.
    def tool_error_message(error, tool_name:)
      case error
      when Mcp::Tool::ArgumentError then "Invalid arguments: #{error.message}"
      when CanCan::AccessDenied then Mcp::Tool::Base::NOT_ALLOWED
      when Mcp::Tool::NotAvailable then "This isn't switched on for this team."
      when ActiveRecord::RecordInvalid then error.message
      when ActiveRecord::RecordNotFound then "#{error.model || "Record"} not found"
      else
        Rails.logger.error("[mcp] tool=#{tool_name} failed: #{error.class}: #{error.message}\n#{Array(error.backtrace).first(10).join("\n")}")
        "Tool failed. The error has been logged."
      end
    end

    # Dynamically creates a FastMcp::Resource subclass for a Mcp::Skill::Base
    # instance. The resource URI is "skill://<name>". Content is rendered
    # per-request via Mcp::Skill::Renderer using the current thread's context.
    def wrap_skill(skill)
      skill_obj = skill

      Class.new(FastMcp::Resource) do
        uri skill_obj.uri
        resource_name skill_obj.name
        description skill_obj.description
        mime_type "text/markdown"

        define_method(:content) do
          ctx = Thread.current[:mcp_context]
          raise "missing per-request MCP context" if ctx.nil?
          Mcp::Skill::Renderer.new(skill: skill_obj, context: ctx).call
        end
      end
    end
  end
end
