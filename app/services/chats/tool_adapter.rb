# frozen_string_literal: true

module Chats
  # Bridges Mcp::Tool::Base descendants into RubyLLM::Tool subclasses so the
  # in-app chat (powered by ruby_llm's acts_as_chat) uses the same registry
  # as the MCP server. Each adaptation is per-context: the wrapper class
  # closes over a specific Mcp::Tool::Context so the running chat's user +
  # team scope every tool call.
  module ToolAdapter
    # What Mcp::Server publishes for a tool that declares no arguments.
    EMPTY_ARGUMENTS_SCHEMA = {type: "object", properties: {}}.freeze

    module_function

    def adapt_all(context:)
      Mcp::Tool::Loader.load_all.select { |t| t.available_to?(context.team) && !t.hidden_from_in_app_agent? }.map { |t| adapt(t, context: context) }
    end

    # `fixed` arguments are set here. The model isn't told about them and can't
    # change them. A call with a `withheld` one is refused.
    def adapt(tool_class, context:, fixed: {}, withheld: [])
      our_tool = tool_class
      ctx = context

      Class.new(RubyLLM::Tool) do
        description our_tool.description.to_s

        # Hand ruby_llm the tool's JSON Schema as is, so the agent sees what
        # an MCP client gets from tools/list.
        parameters(ToolAdapter.schema_without(our_tool.arguments_schema || EMPTY_ARGUMENTS_SCHEMA, fixed.keys + withheld))

        # ruby_llm calls tool_instance.name to get the wire name. Override
        # the instance method so external clients see our snake_case names.
        define_method(:name) { our_tool.tool_name }

        # ruby_llm asks this for every call the model makes. When it says
        # yes, the call is saved as pending instead of run, and waits for
        # ChatChannel#approve or #decline.
        define_method(:requires_approval?) do |tool_call = nil|
          our_tool.requires_approval?(ToolAdapter.string_arguments(tool_call))
        end

        # ruby_llm passes the arguments as keywords. A bare **args accepts
        # any of them, so the MCP tool's own validation decides.
        define_method(:execute) do |**args|
          string_args = args.transform_keys(&:to_s).merge(fixed)
          refused = string_args.keys & withheld
          raise Mcp::Tool::ArgumentError, "#{refused.to_sentence} can't be used here." if refused.any?
          our_tool.new.invoke(arguments: string_args, context: ctx)
        rescue => e
          {error: Mcp::Server.tool_error_message(e, tool_name: our_tool.tool_name)}
        end
      end
    end

    def schema_without(schema, names)
      return schema if names.empty?

      {**schema, properties: schema[:properties].except(*names.map(&:to_sym)), required: Array(schema[:required]) - names}
    end

    # What the chat panel shows above Approve and Decline for a pending
    # call (a RubyLLM::ToolCall).
    def approval_summary(tool_call, context:)
      tool_class = Mcp::Tool::Loader.load_all.find { |t| t.tool_name == tool_call.name }
      return "Run #{tool_call.name}" if tool_class.nil?

      tool_class.new.approval_summary(arguments: string_arguments(tool_call), context: context)
    end

    def string_arguments(tool_call)
      arguments = tool_call&.arguments
      arguments.is_a?(Hash) ? arguments.transform_keys(&:to_s) : {}
    end
  end
end
