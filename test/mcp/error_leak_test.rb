# frozen_string_literal: true

require "test_helper"

module Mcp
  # fast-mcp answers an exception it rescues itself with the message and the
  # full Ruby backtrace. Whatever a caller sends, a response must never carry
  # file paths, gem versions or line numbers.
  class ErrorLeakTest < ActionDispatch::IntegrationTest
    LEAK = %r{\.rb:\d|/Users/|/rails/|gems/|/usr/local|\bapp/|\.rb\b}

    setup do
      @user = create(:onboarded_user)
      @team = @user.current_team
      app = create(:platform_application, team: @team)
      @token = Doorkeeper::AccessToken.create!(
        resource_owner_id: @user.id, application: app, scopes: "read write delete", token: SecureRandom.hex
      )
    end

    def post_mcp(body, raw: false)
      post "/mcp/messages",
        params: raw ? body : body.to_json,
        headers: {"Authorization" => "Bearer #{@token.token}", "Content-Type" => "application/json"}
    end

    def rpc(method, params = :omit, id: 1)
      body = {jsonrpc: "2.0", id: id, method: method}
      body[:params] = params unless params == :omit
      post_mcp(body)
    end

    def assert_no_leak
      refute_match LEAK, response.body, "response leaked internals: #{response.body[0, 400]}"
    end

    MALFORMED = {
      "arguments as a string" => ["tools/call", {name: "team_get_current", arguments: "x"}],
      "arguments as an array" => ["tools/call", {name: "team_get_current", arguments: [1, 2]}],
      "arguments as a number" => ["tools/call", {name: "team_get_current", arguments: 7}],
      "arguments with a nested non-hash" => ["tools/call", {name: "subscribers_list", arguments: {limit: {a: 1}, query: [1]}}],
      "params as an array" => ["tools/call", [1, 2]],
      "params as a string" => ["tools/call", "x"],
      "params as a number" => ["tools/call", 5],
      "missing params" => ["tools/call", :omit],
      "name as an array" => ["tools/call", {name: [1], arguments: {}}],
      "name as a hash" => ["tools/call", {name: {a: 1}, arguments: {}}],
      "name as a number" => ["tools/call", {name: 5}],
      "resources/read with a bad uri" => ["resources/read", {uri: "::::nope"}],
      "resources/read with a non-string uri" => ["resources/read", {uri: [1]}],
      "resources/read with a hash uri" => ["resources/read", {uri: {a: 1}}],
      "resources/read with array params" => ["resources/read", [1]],
      "resources/subscribe with a non-string uri" => ["resources/subscribe", {uri: {a: 1}}],
      "resources/subscribe with string params" => ["resources/subscribe", "x"],
      "resources/unsubscribe with array params" => ["resources/unsubscribe", [1]],
      "initialize with array params" => ["initialize", [1]],
      "initialize with a non-hash clientInfo" => ["initialize", {clientInfo: "x", capabilities: 3}],
      "method as a number" => [5, {}],
      "method as an array" => [[1], {}],
      "unknown method" => ["nope/nope", [1]]
    }.freeze

    MALFORMED.each do |label, (method, params)|
      test "#{label} leaks no internals" do
        # Resource and subscribe handlers only answer after the handshake.
        rpc("notifications/initialized", :omit, id: nil) if method.to_s.start_with?("resources/")
        rpc(method, params)
        assert_no_leak
      end
    end

    test "a JSON-RPC body that is not an object leaks no internals" do
      ["[1,2]", "5", "\"x\"", "null", "true"].each do |raw|
        post_mcp(raw, raw: true)
        assert_no_leak
      end
    end

    test "an id that is not a scalar leaks no internals" do
      post_mcp({jsonrpc: "2.0", id: {a: 1}, method: "tools/call", params: {name: "team_get_current", arguments: 7}})
      assert_no_leak
    end

    # Swaps a method for one that raises, for the length of the block.
    def raising(object, method, message)
      singleton = object.singleton_class
      singleton.send(:define_method, method) { |*, **| raise message }
      yield
    ensure
      singleton.send(:remove_method, method)
    end

    test "a tool that raises in its authorization check leaks no internals" do
      tool = Mcp::Server.instance.instance_variable_get(:@tools)["team_get_current"]
      raising(tool, :input_schema, "boom at /Users/x/app/foo.rb:12") do
        rpc("tools/call", {name: "team_get_current", arguments: {}})
      end
      assert_no_leak
      assert_includes response.body, "Unauthorized"
    end

    test "a failure while handling a request is logged and answered generically" do
      raising(Mcp::Server.instance, :handle_tools_list, "secret detail") do
        rpc("tools/list", {})
      end
      assert_no_leak
      refute_includes response.body, "secret detail"
      assert_equal "Internal error. It has been logged.", JSON.parse(response.body).dig("error", "message")
    end

    test "a failure outside request handling is answered generically" do
      transport = Mcp::Server.rack_app && Mcp::Server.instance.instance_variable_get(:@transport)
      status, _, body = transport.send(:handle_internal_error, RuntimeError.new("secret /Users/x/y.rb:1"))
      assert_equal 500, status
      refute_includes body.join, "secret"
    end

    test "legitimate errors keep their messages" do
      rpc("tools/call", {name: "no_such_tool", arguments: {}})
      assert_match(/Tool not found: no_such_tool/, response.body)

      rpc("nope/nope")
      assert_match(/Method not found/, response.body)

      rpc("tools/call", {name: "subscribers_list", arguments: {limit: "x"}})
      assert_match(/Invalid arguments/i, response.body)
    end
  end
end
