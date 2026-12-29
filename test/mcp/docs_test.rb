# frozen_string_literal: true

require "test_helper"

# docs/mcp.md is what people copy tool calls from, so it has to name the tools
# the server has.
class McpDocsTest < ActiveSupport::TestCase
  DOC = Rails.root.join("docs/mcp.md").read
  GROUPS = %w[subscribers campaigns emails brand segments email_templates sender_addresses events sequences signup_forms team llm].freeze

  test "the tools table lists every tool and no others" do
    table = DOC[/^\| Domain .*?(?=\n\n)/m]

    assert_equal registered.sort, table.scan(/`([^`]+)`/).flatten.sort
  end

  test "every tool the guide names exists" do
    named = DOC.scan(/\b(?:#{GROUPS.join("|")})[._][a-z_]+(?=[`"( ])/).uniq - %w[email_templates sender_addresses]

    assert_empty named - registered
  end

  test "example calls only pass arguments the tools take" do
    calls = DOC.scan(/```json\n(.*?)```/m).flatten.map { |json| JSON.parse(json) }
    refute_empty calls

    calls.each do |call|
      tool = tools.find { it.tool_name == call["name"] }
      assert_empty call["arguments"].keys - tool.arguments_schema[:properties].keys.map(&:to_s), call["name"]
    end
  end

  private

  # Other tests define tool classes of their own.
  def tools = Mcp::Tool::Loader.load_all.select { it.name.to_s.start_with?("Mcp::Tools::") }

  def registered = tools.map(&:tool_name)
end
