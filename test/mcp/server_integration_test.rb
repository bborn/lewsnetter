# frozen_string_literal: true

require "test_helper"

module Mcp
  class ServerIntegrationTest < ActionDispatch::IntegrationTest
    setup do
      @user = create(:onboarded_user)
      @team = @user.current_team
      @platform_application = create(:platform_application, team: @team)
      @token = Doorkeeper::AccessToken.create!(
        resource_owner_id: @user.id,
        application: @platform_application,
        scopes: "read write delete",
        token: SecureRandom.hex
      )
    end

    def post_mcp(body)
      post "/mcp/messages",
        params: body.to_json,
        headers: {
          "Authorization" => "Bearer #{@token.token}",
          "Content-Type" => "application/json"
        }
    end

    test "401 without auth" do
      post "/mcp/messages", params: "{}", headers: {"Content-Type" => "application/json"}
      assert_response :unauthorized
      payload = JSON.parse(response.body)
      assert_equal(-32001, payload["error"]["code"])
    end

    test "initialize handshake returns server info" do
      post_mcp(jsonrpc: "2.0", id: 1, method: "initialize", params: {
        protocolVersion: "2025-06-18",
        capabilities: {},
        clientInfo: {name: "test", version: "0.0.1"}
      })
      assert_response :success
      payload = JSON.parse(response.body)
      assert_equal "2.0", payload["jsonrpc"]
      assert_equal 1, payload["id"]
      assert_equal "lewsnetter", payload.dig("result", "serverInfo", "name")
    end

    # Streamable HTTP: 202 and no body. Codex drops the connection on
    # anything else.
    test "notifications and client responses get 202 with an empty body, and nothing on open streams" do
      io = open_sse(@token)
      before = io.string.dup
      [
        {method: "notifications/initialized"},
        {method: "notifications/cancelled", params: {requestId: 1, reason: "timeout"}},
        {method: "notifications/roots/list_changed"},
        {method: "notifications/not_a_real_one"},
        {id: 7, result: {}},
        {id: 8, error: {code: -32601, message: "no"}}
      ].each do |message|
        post_mcp(jsonrpc: "2.0", **message)
        assert_equal [202, "", nil], [response.status, response.body, response.media_type], message.inspect
      end
      assert_equal before, io.string.gsub(/: keep-alive \d+\n\n/, "")
    end

    test "requests, unknown methods and broken JSON still get an answer" do
      post_mcp(jsonrpc: "2.0", id: 9, method: "ping")
      assert_equal [200, 9, {}], [response.status, *JSON.parse(response.body).values_at("id", "result")]
      post_mcp(jsonrpc: "2.0", id: 10, method: "no/such")
      assert_equal [200, -32601], [response.status, JSON.parse(response.body).dig("error", "code")]
      post "/mcp/messages", params: "{nope", headers: {"Authorization" => "Bearer #{@token.token}", "Content-Type" => "application/json"}
      assert_equal [200, -32600], [response.status, JSON.parse(response.body).dig("error", "code")]
    end

    test "tools/list includes team_get_current" do
      post_mcp(jsonrpc: "2.0", id: 2, method: "tools/list")
      assert_response :success
      payload = JSON.parse(response.body)
      names = payload.dig("result", "tools").map { |t| t["name"] }
      assert_includes names, "team_get_current"
    end

    # MCP hosts decide what to confirm from these hints, so a read must say
    # it only reads, and a delete or a send must say it can't be undone.
    test "tools for block emails are listed and work only for teams with the editor" do
      @team.update!(email_builder_enabled: false)
      names = -> {
        post_mcp(jsonrpc: "2.0", id: 2, method: "tools/list")
        JSON.parse(response.body).dig("result", "tools").map { |t| t["name"] }
      }
      off = names.call
      post_mcp(jsonrpc: "2.0", id: 3, method: "tools/call", params: {name: "brand_get", arguments: {}})
      assert_includes response.body, "switched on for this team"

      @team.update!(email_builder_enabled: true)
      assert_equal %w[brand_get brand_update emails_block_guide emails_create emails_edit emails_preview emails_read emails_templates], (names.call - off).sort
      post_mcp(jsonrpc: "2.0", id: 4, method: "tools/call", params: {name: "emails_create", arguments: {
        subject: "Hi", blocks: [{type: "columns", columns: [[{type: "heading", props: {text: "A", level: 2}}], [{type: "text", props: {text: "<p>B</p>"}}]]}]
      }})
      email = JSON.parse(JSON.parse(response.body).dig("result", "content", 0, "text"))["email"]
      assert_equal %w[columns footer], email["blocks"].pluck("type")
    end

    test "tools/list tells hosts which tools only read and which destroy or send" do
      post_mcp(jsonrpc: "2.0", id: 2, method: "tools/list")
      hints = JSON.parse(response.body).dig("result", "tools").to_h { |t| [t["name"], t["annotations"]] }

      assert_equal({"readOnlyHint" => true}, hints["subscribers_list"])
      assert_equal({"readOnlyHint" => false}, hints["subscribers_update"])
      %w[campaigns_delete subscribers_delete sequences_set_enabled sequences_update campaigns_send_now campaigns_schedule campaigns_resume_send].each do |name|
        assert_equal({"readOnlyHint" => false, "destructiveHint" => true}, hints[name], name)
      end
      assert hints.values.all?, "every tool should carry annotations"
    end

    test "tools/call team_get_current returns the calling team" do
      post_mcp(jsonrpc: "2.0", id: 3, method: "tools/call", params: {
        name: "team_get_current",
        arguments: {}
      })
      assert_response :success
      payload = JSON.parse(response.body)
      content = payload.dig("result", "content")
      refute_nil content, "Expected result.content in #{payload.inspect}"
      # FastMcp wraps non-content tool results as [{type:"text", text: <string>}].
      # Our wrapper JSON-encodes Hash returns so external clients can parse them.
      assert_equal 1, content.length
      text = content.first["text"]
      parsed = JSON.parse(text)
      assert_equal @team.id, parsed["id"]
      assert_equal @team.name, parsed["name"]
      assert_equal @team.to_param, parsed["slug"]
    end

    # Regression: arguments came in as **symbol-keyed kwargs from FastMcp, but
    # tools look up arguments["id"] (string), so id was nil at the call site
    # and find_by!(id: nil) blew up with "id IS NULL" SQL. The wrapper now
    # transforms keys to strings before invoking. Don't let this slip again.
    test "tools/call passes arguments through with string keys (id arg reaches the tool)" do
      sub = @team.subscribers.create!(email: "alice@example.com", external_id: "ext-1", subscribed: true)
      post_mcp(jsonrpc: "2.0", id: 4, method: "tools/call", params: {
        name: "subscribers_get",
        arguments: {id: sub.id}
      })
      assert_response :success
      payload = JSON.parse(response.body)
      content = payload.dig("result", "content")
      refute_nil content, "Expected result.content in #{payload.inspect}"
      text = content.first["text"]
      parsed = JSON.parse(text)
      assert_equal sub.id, parsed.dig("subscriber", "id"),
        "Expected subscriber.id == #{sub.id}, got #{parsed.inspect}"
      assert_equal "alice@example.com", parsed.dig("subscriber", "email")
    end

    def tool_error_text(name, arguments)
      post_mcp(jsonrpc: "2.0", id: 5, method: "tools/call", params: {name: name, arguments: arguments})
      assert_response :success
      result = JSON.parse(response.body)["result"]
      assert_equal true, result["isError"]
      result.dig("content", 0, "text")
    end

    test "tools/call reports a missing record without SQL or a backtrace" do
      text = tool_error_text("subscribers_get", {id: 999_999})

      assert_equal "Subscriber not found", text
    end

    test "tools/call keeps validation and argument messages" do
      assert_equal "Validation failed: Name can't be blank", tool_error_text("segments_create", {name: ""})
      assert_match(/\AInvalid arguments: /, tool_error_text("subscribers_get", {id: "nope"}))
    end

    test "tools/call refuses a write tool to a read-only member and allows an admin" do
      member = create(:onboarded_user)
      create(:membership, team: @team, user: member)
      sub = @team.subscribers.create!(email: "keep@example.com", subscribed: true)
      admin_token = @token
      @token = Doorkeeper::AccessToken.create!(resource_owner_id: member.id, application: @platform_application,
        scopes: "read write delete", token: SecureRandom.hex)

      assert_equal Mcp::Tool::Base::NOT_ALLOWED, tool_error_text("subscribers_delete", {id: sub.id})
      assert Subscriber.exists?(sub.id)

      @token = admin_token
      post_mcp(jsonrpc: "2.0", id: 6, method: "tools/call", params: {name: "subscribers_delete", arguments: {id: sub.id}})
      assert_equal false, JSON.parse(response.body).dig("result", "isError")
      assert_not Subscriber.exists?(sub.id)
    end

    # FastMcp writes every response to every open SSE stream. Any token can
    # open one, so a stream must only carry results for the token's own
    # user and team.
    def open_sse(token, params = {})
      io = StringIO.new
      get "/mcp/sse", params: params, headers: {"Authorization" => "Bearer #{token.token}"},
        env: {"rack.hijack" => -> { io }, "rack.hijack_io" => io}
      (@sse_streams ||= []) << io
      io
    end

    def sse_results(io)
      io.string.scan(/^data: (\{.*\})$/).map { |(json)| JSON.parse(json) }.select { |message| message.key?("result") }
    end

    def other_team_token
      outsider = create(:onboarded_user)
      application = create(:platform_application, team: outsider.current_team)
      Doorkeeper::AccessToken.create!(resource_owner_id: outsider.id, application: application,
        scopes: "read write delete", token: SecureRandom.hex)
    end

    teardown { @sse_streams&.each(&:close) }

    test "another team's SSE stream does not receive this team's tool results" do
      outsider_stream = open_sse(other_team_token)

      post_mcp(jsonrpc: "2.0", id: 7, method: "tools/call", params: {name: "team_get_current", arguments: {}})

      assert_equal @team.name, JSON.parse(JSON.parse(response.body).dig("result", "content", 0, "text"))["name"]
      assert_empty sse_results(outsider_stream)
    end

    test "an SSE stream that reuses another team's client_id does not take over its results" do
      open_sse(@token, client_id: "shared-client")
      takeover = open_sse(other_team_token, client_id: "shared-client")

      post_mcp(jsonrpc: "2.0", id: 8, method: "tools/call", params: {name: "team_get_current", arguments: {}})

      assert_empty sse_results(takeover)
    end

    test "another member's SSE stream on the same team does not receive this caller's results" do
      member = create(:onboarded_user)
      create(:membership, team: @team, user: member)
      member_stream = open_sse(Doorkeeper::AccessToken.create!(resource_owner_id: member.id,
        application: @platform_application, scopes: "read", token: SecureRandom.hex))

      post_mcp(jsonrpc: "2.0", id: 10, method: "tools/call", params: {name: "team_get_current", arguments: {}})

      assert_empty sse_results(member_stream)
    end

    test "the caller's own SSE stream still receives its results" do
      own_stream = open_sse(@token)

      post_mcp(jsonrpc: "2.0", id: 9, method: "tools/call", params: {name: "team_get_current", arguments: {}})

      assert_equal [9], sse_results(own_stream).map { |message| message["id"] }
    end

    test "a read-only token's stream on the same user and team does not receive a full token's results" do
      read_token = Doorkeeper::AccessToken.create!(resource_owner_id: @user.id, application: @platform_application,
        scopes: "mcp:read", token: SecureRandom.hex)
      read_stream = open_sse(read_token)

      post_mcp(jsonrpc: "2.0", id: 12, method: "tools/call", params: {name: "team_get_current", arguments: {}})

      assert_empty sse_results(read_stream)
    end

    test "another token reusing a client_id does not close the owner's stream" do
      owner_stream = open_sse(@token, client_id: "kept-client")
      open_sse(other_team_token, client_id: "kept-client")

      post_mcp(jsonrpc: "2.0", id: 13, method: "tools/call", params: {name: "team_get_current", arguments: {}})

      refute owner_stream.closed?
      assert_equal [13], sse_results(owner_stream).map { |message| message["id"] }
    end

    test "a dropped SSE stream does not break the caller's response" do
      dropped = open_sse(@token)
      def dropped.write(data) = data.start_with?("data: ") ? raise(Errno::EPIPE) : super

      post_mcp(jsonrpc: "2.0", id: 11, method: "tools/call", params: {name: "team_get_current", arguments: {}})

      assert_response :success
      assert_equal 11, JSON.parse(response.body)["id"]
    end

    test "tools/call hides the message of an unexpected error" do
      tool = Mcp::Tools::Team::GetCurrent
      original = tool.instance_method(:call)
      tool.define_method(:call) { |**| raise "boom at /srv/app/secret.rb" }

      text = tool_error_text("team_get_current", {})

      assert_equal "Tool failed. The error has been logged.", text
    ensure
      tool.define_method(:call, original)
    end
  end
end
