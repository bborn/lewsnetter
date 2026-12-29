# frozen_string_literal: true

module Mcp
  module Tool
    # For the tools that write Markdown or MJML. See AgentPictureRule.
    module PictureRule
      KINDS = {"body_markdown" => :markdown, "body_mjml" => :mjml, "mjml_body" => :template}.freeze

      private

      # Before the save opens a transaction, because the email is built in Node.
      def check_pictures(attributes, record = nil)
        KINDS.each do |name, kind|
          next unless attributes[name].present?
          AgentPictureRule.check!(attributes[name], before: record&.public_send(name), kind: kind)
        end
      rescue AgentPictureRule::Refused => e
        raise Mcp::Tool::ArgumentError, "Nothing was changed. #{e.message}. Write it without the tag, or let the person put it in."
      rescue EmailBlocks::Worker::Unavailable => e
        Rails.logger.error("[mcp] #{self.class.tool_name}: #{e.message}")
        raise Mcp::Tool::ArgumentError, "Nothing was changed. The email couldn't be checked just now. Try again in a minute."
      end
    end
  end
end
