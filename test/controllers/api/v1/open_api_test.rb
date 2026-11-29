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

  # Production doesn't require factory_bot at boot, so the document loads
  # the factories itself on first render and must not save any examples.
  test "loads the factories when none are defined and saves nothing" do
    paths = FactoryBot.definition_file_paths.dup
    FactoryBot::Internal.reset_configuration
    FactoryBot::Internal.register_default_strategies
    refute FactoryBot.factories.any?

    assert_no_difference %w[Team.count User.count Campaign.count Subscriber.count SenderAddress.count] do
      get "/api/v1/openapi.yaml"
    end

    assert_response :ok
    assert FactoryBot.factories.any?
  ensure
    FactoryBot.definition_file_paths = paths if paths
    FactoryBot.reload
  end
end
