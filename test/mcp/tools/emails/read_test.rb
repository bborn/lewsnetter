# frozen_string_literal: true

require "test_helper"
require "support/block_email_tools"

module Mcp
  module Tools
    module Emails
      class ReadTest < ActiveSupport::TestCase
        include BlockEmailTools

        test "gives the blocks with their ids, the revision, the brand and what is left to fix" do
          campaign = draft(preheader: "Back")
          BrandKit.create!(team: @team, name: "Northlight", look: {colors: {primary: "#7c2d12"}})

          result = call(Read, id: campaign.id)

          assert_equal [campaign.id, "draft", revision(campaign), "Bowls", "Back"], result[:email].values_at(:id, :status, :revision, :subject, :preheader)
          assert_equal campaign.body_blocks["blocks"].pluck("id"), result[:email][:blocks].pluck("id")
          assert_equal ["Northlight", "#7c2d12"], [result[:brand][:name], result[:brand][:changed_from_plain].dig("colors", "primary")]
          assert_includes result[:before_sending].join, "sender_addresses_list"
          assert_match(/editor/, result[:open_in_editor])
        end

        test "warns about a footer that is hard to read" do
          campaign = draft
          blocks = campaign.body_blocks
          blocks["theme"] = {"colors" => {"muted" => "#767676", "canvas" => "#ffffff"}, "dark" => {"muted" => "#666670"}}
          campaign.update!(body_blocks: blocks)

          assert_match(/footer is hard to read in dark mode/, call(Read, id: campaign.id).values_at(:before_sending, :worth_fixing).flatten.join(" "))
        end

        test "only the team's own emails, and only ones made of blocks" do
          assert_raises(ActiveRecord::RecordNotFound) { call(Read, id: draft(@stranger).id) }
          markdown = @team.campaigns.create!(subject: "Plain", body_markdown: "Hi")
          assert_match(/isn't made of blocks/, refusal(Read, id: markdown.id))
        end

        test "with the switch off, for the emails a team has and never for a new one" do
          campaign = draft
          @team.update!(email_builder_enabled: false)
          assert_equal campaign.id, call(Read, id: campaign.id).dig(:email, :id)
          assert_raises(Mcp::Tool::NotAvailable) { call(Create, subject: "New") }
          assert_raises(Mcp::Tool::NotAvailable) { call(Create, subject: "Copy", copy_from: campaign.id) }
          campaign.destroy!
          assert_raises(Mcp::Tool::NotAvailable) { call(Read, id: campaign.id) }
        end
      end
    end
  end
end
