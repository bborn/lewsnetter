# frozen_string_literal: true

module Mcp
  module Tool
    # A tool was called with arguments it can't use. The message goes back to
    # the caller. In its own file so it can be loaded before Base is.
    class ArgumentError < StandardError; end
  end
end
