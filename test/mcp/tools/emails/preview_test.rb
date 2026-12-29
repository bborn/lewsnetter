# frozen_string_literal: true

require "test_helper"
require "support/block_email_tools"

module Mcp
  module Tools
    module Emails
      class PreviewTest < ActiveSupport::TestCase
        include BlockEmailTools

        test "fills in one reader's details, or nobody's" do
          campaign = draft
          reader = @team.subscribers.create!(email: "alice@example.com", name: "Alice Smith", external_id: "a", subscribed: true)

          assert_includes call(Preview, id: campaign.id, subscriber_id: reader.id)[:text], "Hi Alice"
          result = call(Preview, id: campaign.id)
          refute_includes result[:text], "Alice"
          refute result.key?(:html)
          assert_equal result[:bytes], call(Preview, id: campaign.id, html: true)[:html].bytesize
        end

        test "only this team's emails and readers" do
          theirs = @stranger.subscribers.create!(email: "bob@example.com", external_id: "b", subscribed: true)
          assert_raises(ActiveRecord::RecordNotFound) { call(Preview, id: draft.id, subscriber_id: theirs.id) }
          assert_raises(ActiveRecord::RecordNotFound) { call(Preview, id: draft(@stranger).id) }
        end
      end
    end
  end
end
