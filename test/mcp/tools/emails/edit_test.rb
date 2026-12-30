# frozen_string_literal: true

require "test_helper"
require "support/block_email_tools"
require "support/swaps_methods"

module Mcp
  module Tools
    module Emails
      class EditTest < ActiveSupport::TestCase
        include BlockEmailTools
        include SwapsMethods

        setup { @campaign = draft }

        def edit(*ops, revision: revision(@campaign), id: @campaign.id) = call(Edit, id: id, revision: revision, ops: ops)

        def first_heading = @campaign.reload.body_blocks["blocks"].find { it["type"] == "heading" }

        test "saves the operations and gives the next revision" do
          result = edit(
            {op: "meta", patch: {subject: "Glaze class"}},
            {op: "update", id: first_heading["id"], props: {text: "Learn to glaze"}},
            {op: "insert", block: {id: "extra", type: "columns", columns: [[{type: "text", props: {text: "<p>One</p>"}}], [{type: "text", props: {text: "<p>Two</p>"}}]]}}
          )

          assert result[:saved]
          assert_equal ["meta", first_heading["id"], "extra"], result[:touched]
          assert_equal revision(@campaign), result[:revision]
          assert_equal ["Glaze class", "Learn to glaze"], [@campaign.subject, first_heading.dig("props", "text")]
          assert_equal %w[v theme blocks].sort, @campaign.body_blocks.keys.sort
          assert_includes result[:order], "extra columns"
          assert edit({op: "remove", id: "extra"}, revision: result[:revision])[:saved]
        end

        test "a person's change in between is kept, and the agent gets it" do
          read = revision(@campaign)
          @campaign.update!(subject: "The person's words")

          result = edit({op: "meta", patch: {subject: "Mine"}}, revision: read)

          assert_equal [false, "The person's words"], [result[:saved], result[:email][:subject]]
          assert_equal "The person's words", @campaign.reload.subject
          assert edit({op: "meta", patch: {subject: "Mine"}}, revision: result[:email][:revision])[:saved]
        end

        test "a refused edit changes nothing and says why" do
          before = revision(@campaign)
          message = assert_raises(Mcp::Tool::ArgumentError) { edit({op: "meta", patch: {subject: "New"}}, {op: "update", id: first_heading["id"], style: {size: 900}}) }.message

          assert_match(/\ANothing was changed\. ops\[1\] .*must be between 12 and 120px/, message)
          assert_equal before, revision(@campaign)
        end

        test "refuses too much before anything is worked out" do
          swapping(EmailBlocks::Agent, :edit, ->(*) { raise "should not get this far" }) do
            columns = Array.new(200) { Array.new(200) { {type: "divider"} } }
            message = assert_raises(Mcp::Tool::ArgumentError) { edit({op: "insert", block: {type: "columns", columns: columns}}) }.message
            assert_match(/ops: must be under 500 KB/, message)
          end
        end

        test "merge tags that can't work are refused" do
          message = assert_raises(Mcp::Tool::ArgumentError) { edit({op: "update", id: first_heading["id"], props: {text: "{% include 'secrets' %}"}}) }.message
          assert_match(/Nothing was changed/, message)
        end

        # Once a person has scheduled an email, what goes out is what they saw.
        test "only a draft can be changed" do
          %w[scheduled sending sent failed].each do |status|
            @campaign.update_columns(status: status)
            assert_match(/This email is #{status}, and only a draft/, assert_raises(Mcp::Tool::ArgumentError, status) { edit({op: "meta", patch: {subject: "New"}}) }.message)
          end
          assert_equal "Bowls", @campaign.reload.subject
        end

        test "an email scheduled while the edit was being checked stays as it was" do
          autosave = EmailBlocks::Autosave.new(@campaign, whodunnit: nil, drafts_only: true)
          @campaign.define_singleton_method(:valid?) { |*| Campaign.where(id: id).update_all(status: "scheduled") && super() }

          result = autosave.save({"subject" => "New"}, revision: revision(@campaign))

          assert_equal [:refused, "Bowls"], [result.state, Campaign.find(@campaign.id).subject]
        end

        test "an agent's edit keeps its own line in the history" do
          @campaign.versions.last.update_columns(whodunnit: @user.id.to_s)
          assert_difference -> { @campaign.versions.count }, 2 do
            edit({op: "meta", patch: {subject: "One"}})
            edit({op: "meta", patch: {subject: "Two"}})
          end
        end

        test "another team's email is not found" do
          theirs = draft(@stranger)
          assert_raises(ActiveRecord::RecordNotFound) { edit({op: "meta", patch: {subject: "Mine"}}, id: theirs.id, revision: revision(theirs)) }
          assert_equal "Bowls", theirs.reload.subject
        end

        test "someone who may only read can't edit" do
          ctx = Mcp::Tool::Context.new(user: member, team: @team)
          assert_raises(CanCan::AccessDenied) { Edit.new.invoke(arguments: {"id" => @campaign.id, "revision" => revision(@campaign), "ops" => [{"op" => "meta", "patch" => {"subject" => "x"}}]}, context: ctx) }
        end

        test "says to try again when the rules can't be checked" do
          down = ->(*) { raise EmailBlocks::Worker::Unavailable, "gone from /srv" }
          swapping(EmailBlocks::Agent, :ask, down) do
            assert_match(/Try again in a minute/, refusal(Edit, id: @campaign.id, revision: revision(@campaign), ops: [{op: "remove", id: "b1"}]))
          end
        end
      end
    end
  end
end
