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
          assert_match(/“See the times” goes nowhere/, result[:before_sending].join)
          assert_equal revision(campaign), result[:email][:revision]
        end

        test "starts from an example, or from an earlier email" do
          assert_equal "logo", call(Create, subject: "New")[:email][:blocks].first["type"]

          earlier = draft(preheader: "Back on the shelf")
          earlier.update_columns(status: "sent")
          copied = call(Create, subject: "Next", copy_from: earlier.id)[:email]
          assert_equal ["draft", "Next", "Back on the shelf"], copied.values_at(:status, :subject, :preheader)
          assert_equal earlier.body_blocks["blocks"].size, copied[:blocks].size
        end

        test "refuses what an email can't hold, and saves nothing" do
          assert_no_difference -> { Campaign.count } do
            assert_match(/blocks\[0\]\.type: must be one of logo/, refusal(Create, subject: "Hi", blocks: [{type: "video"}]))
            assert_match(/Nothing was changed/, refusal(Create, subject: "Hi", blocks: [{type: "text", props: {text: "<p>{% include 'secrets' %}</p>"}}]))
            assert_match(/not both/, refusal(Create, subject: "Hi", blocks: [{type: "footer"}], copy_from: 1))
          end
        end

        test "another team's email can't be copied" do
          theirs = draft(@stranger)
          assert_raises(ActiveRecord::RecordNotFound) { call(Create, subject: "Hi", copy_from: theirs.id) }
        end

        test "someone who may only read can't create" do
          assert_raises(CanCan::AccessDenied) { Create.new.invoke(arguments: {"subject" => "Hi"}, context: Mcp::Tool::Context.new(user: member, team: @team)) }
        end
      end
    end
  end
end
