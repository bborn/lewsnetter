require "test_helper"
require "yaml"

class Api::V1::OpenApiTest < ActionDispatch::IntegrationTest
  test "generates the OpenAPI document with campaign schemas and list examples" do
    get "/api/v1/openapi.yaml"

    assert_response :ok
    document = YAML.safe_load(response.body)
    assert_equal "3.1.0", document.fetch("openapi")

    schemas = document.fetch("components").fetch("schemas")
    %w[CampaignAttributes CampaignParameters CampaignParametersUpdate].each do |schema|
      assert schemas.dig(schema, "properties", "subject"), "missing subject in #{schema}"
    end

    paths = document.fetch("paths")
    list_response = paths.fetch("/teams/{team_id}/campaigns").dig("get", "responses", "200", "content", "application/json")
    assert_equal "#/components/schemas/CampaignAttributes", list_response.dig("schema", "items", "$ref")
    assert list_response.fetch("example").first.fetch("subject").present?
    assert paths.fetch("/campaigns/{id}").key?("put")
  end

  test "documents the team event track operation" do
    paths, track = event_push_operation("track")
    assert paths.dig("/subscribers/{subscriber_id}/events", "post")

    body = track.fetch("requestBody")
    assert_equal true, body.fetch("required")
    schema = body.dig("content", "application/json", "schema")
    assert_equal ["external_id"], schema.fetch("required")
    assert_equal %w[event event_name name_event], schema.fetch("anyOf").flat_map { |option| option.fetch("required") }.sort
    assert_equal %w[201 400 404 422], track.fetch("responses").keys.sort
    assert_equal "boolean", schema.dig("properties", "auto_create", "type")
    assert_equal "object", schema.dig("properties", "properties", "type")
    receipt = track.dig("responses", "201", "content", "application/json", "schema")
    assert_equal %w[created_at id name occurred_at subscriber_id updated_at], receipt.fetch("required").sort
    assert_equal "integer", receipt.dig("properties", "id", "type")
    assert_equal "integer", receipt.dig("properties", "subscriber_id", "type")
  end

  test "documents the team event bulk operation" do
    _, bulk = event_push_operation("bulk")

    body = bulk.fetch("requestBody")
    assert_equal true, body.fetch("required")
    ndjson = body.dig("content", "application/x-ndjson")
    assert_equal "string", ndjson.dig("schema", "type")
    rows = ndjson.fetch("example").lines.map { |line| JSON.parse(line) }
    assert_equal %w[reader-1 reader-2], rows.map { |row| row.fetch("external_id") }
    assert_equal %w[trial_started plan_upgraded], rows.map { |row| row["name"] || row["event"] }

    receipt = bulk.dig("responses", "200", "content", "application/json", "schema")
    assert_equal %w[created errors processed], receipt.fetch("required").sort
    assert_equal "integer", receipt.dig("properties", "processed", "type")
    assert_equal "integer", receipt.dig("properties", "created", "type")
    assert_equal "array", receipt.dig("properties", "errors", "type")
    assert_equal %w[error line], receipt.dig("properties", "errors", "items", "required").sort
    assert_equal "integer", receipt.dig("properties", "errors", "items", "properties", "line", "type")
    assert_equal "string", receipt.dig("properties", "errors", "items", "properties", "error", "type")
  end

  # Production doesn't require factory_bot at boot, so the document loads
  # the factories itself on first render and must not save any examples.
  test "loads the factories when none are defined and saves nothing" do
    paths = FactoryBot.definition_file_paths.dup
    FactoryBot::Internal.reset_configuration
    FactoryBot::Internal.register_default_strategies
    refute FactoryBot.factories.any?

    assert_no_difference %w[Team.count User.count Campaign.count Subscriber.count SenderAddress.count Event.count] do
      get "/api/v1/openapi.yaml"
    end

    assert_response :ok
    assert FactoryBot.factories.any?
  ensure
    FactoryBot.definition_file_paths = paths if paths
    FactoryBot.reload
  end

  private

  def event_push_operation(action)
    get "/api/v1/openapi.yaml"

    assert_response :ok
    document = YAML.safe_load(response.body)
    assert_match %r{/api/v1\z}, document.fetch("servers").first.fetch("url")
    paths = document.fetch("paths")
    path = "/teams/{team_id}/events/#{action}"
    operation = paths.dig(path, "post")
    assert operation, "missing POST #{path}"
    team_id = operation.fetch("parameters").find { |parameter| parameter["name"] == "team_id" }
    assert team_id, "missing team_id path parameter"
    assert_equal ["path", true, "string"], [team_id.fetch("in"), team_id.fetch("required"), team_id.dig("schema", "type")]
    [paths, operation]
  end
end
