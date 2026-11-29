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
end
