# frozen_string_literal: true

require "test_helper"
require "support/block_email_tools"

module Mcp
  module Tools
    module Emails
      class CreateTest < ActiveSupport::TestCase
        include BlockEmailTools

        test "makes a draft from blocks, adds the footer and says what is missing" do
          result = call(Create, subject: "Open day", preheader: "Saturday", blocks: [
            {id: "head", type: "heading", props: {text: "Come on Saturday", level: 1}},
            {type: "button", props: {text: "See the times"}}
          ])

          campaign = @team.campaigns.find(result[:email][:id])
          assert_equal ["draft", "Open day", "Saturday"], [campaign.status, campaign.subject, campaign.preheader]
          assert_equal %w[heading button footer], campaign.body_blocks["blocks"].pluck("type")
          assert_match(/Button “See the times” has no link/, result[:before_sending].join)
          assert_equal revision(campaign), result[:email][:revision]
        end

        test "starts from an example, or from an earlier email" do
          assert_equal "logo", call(Create, subject: "New")[:email][:blocks].first["type"]

          sender = @team.sender_addresses.create!(email: "ruth@example.com", name: "Ruth", verified: true, ses_status: "verified")
          segment = @team.segments.create!(name: "Regulars")
          earlier = draft(preheader: "Back on the shelf", sender_address: sender, segment: segment)
          earlier.update_columns(status: "sent")
          copied = call(Create, subject: "Next", copy_from: earlier.id)[:email]
          assert_equal ["draft", "Next", "Back on the shelf"], copied.values_at(:status, :subject, :preheader)
          assert_equal earlier.body_blocks["blocks"].size, copied[:blocks].size
          assert_equal [sender.id, nil], @team.campaigns.find(copied[:id]).values_at(:sender_address_id, :segment_id)
          assert_equal [sender.id, segment.id], @team.campaigns.find(call(Create, subject: "Hi", sender_address_id: sender.id, segment_id: segment.id)[:email][:id]).values_at(:sender_address_id, :segment_id)
        end

        test "starts from a template, with its own words unless others are given" do
          ids = call(Templates, purpose: "event", for: "tourism")[:templates].pluck(:id)
          assert_includes ids, "festival"

          made = call(Create, subject: "The Plum Fair", template: "festival")[:email]
          campaign = @team.campaigns.find(made[:id])
          assert_equal ["The Plum Fair", EmailBlocks::Library.find("festival").preheader], [campaign.subject, campaign.preheader]
          theirs = @stranger.sender_addresses.create!(email: "bob@example.com", name: "Bob", verified: true, ses_status: "verified")
          assert_no_difference(["EmailImage.count", "Campaign.count"]) { refusal(Create, subject: "Hi", template: "gift", sender_address_id: theirs.id) }
          assert_match(/There is no template “nope”/, refusal(Create, subject: "Hi", template: "nope"))
          assert_match(/not both/, refusal(Create, subject: "Hi", template: "festival", blocks: [{type: "footer"}]))
        end

        test "refuses what an email can't hold, and saves nothing" do
          assert_no_difference -> { Campaign.count } do
            assert_match(/blocks\[0\]\.type: must be one of logo/, refusal(Create, subject: "Hi", blocks: [{type: "video"}]))
            assert_match(/Nothing was changed/, refusal(Create, subject: "Hi", blocks: [{type: "text", props: {text: "<p>{% include 'secrets' %}</p>"}}]))
            assert_match(/not both/, refusal(Create, subject: "Hi", blocks: [{type: "footer"}], copy_from: 1))
          end
        end

        test "refuses too much before anything is worked out" do
          EmailBlocks::Agent.singleton_class.alias_method(:start_for_real, :start)
          EmailBlocks::Agent.define_singleton_method(:start) { |*| raise "should not get this far" }
          assert_match(/300/, refusal(Create, subject: "Hi", blocks: Array.new(301) { {type: "divider"} }))
          assert_match(/under 500 KB/, refusal(Create, subject: "Hi", blocks: [{type: "text", props: {text: "a" * 500_000}}]))
        ensure
          EmailBlocks::Agent.singleton_class.alias_method(:start, :start_for_real)
        end

        test "nothing of another team's can be used" do
          theirs = draft(@stranger)
          assert_raises(ActiveRecord::RecordNotFound) { call(Create, subject: "Hi", copy_from: theirs.id) }

          sender = @stranger.sender_addresses.create!(email: "bob@example.com", name: "Bob", verified: true, ses_status: "verified")
          segment = @stranger.segments.create!(name: "Theirs")
          assert_no_difference -> { Campaign.count } do
            refusal(Create, subject: "Hi", sender_address_id: sender.id)
            refusal(Create, subject: "Hi", segment_id: segment.id)
          end
        end

        test "someone who may only read can't create" do
          assert_raises(CanCan::AccessDenied) { Create.new.invoke(arguments: {"subject" => "Hi"}, context: Mcp::Tool::Context.new(user: member, team: @team)) }
        end
      end
    end
  end
end
