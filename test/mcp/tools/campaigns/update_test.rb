# frozen_string_literal: true

require "test_helper"

module Mcp
  module Tools
    module Campaigns
      class UpdateTest < ActiveSupport::TestCase
        setup do
          @user = create(:onboarded_user)
          @team = @user.current_team
          @ctx = Mcp::Tool::Context.new(user: @user, team: @team)
          @campaign = @team.campaigns.create!(subject: "Original", status: "draft", body_markdown: "Original body")
        end

        test "refuses to change the content of a sending or sent campaign" do
          %w[sending sent].each do |status|
            campaign = @team.campaigns.create!(subject: "As sent", body_markdown: "Sent copy", status: status)

            error = assert_raises(ActiveRecord::RecordInvalid, status) do
              Update.new.invoke(arguments: {"id" => campaign.id, "body_markdown" => "Rewritten", "subject" => "New"}, context: @ctx)
            end
            assert_match(/Subject and Body can't change once a campaign is #{status}/, error.message)
            assert_equal ["As sent", "Sent copy"], campaign.reload.values_at(:subject, :body_markdown)
          end
        end

        test "a scheduled email made of blocks keeps its words, and a draft doesn't have to" do
          blocks = JSON.parse(file_fixture("email_blocks/shop.json").read)
          campaign = @team.campaigns.create!(subject: "As seen", body_blocks: blocks, status: "scheduled", scheduled_for: 1.day.from_now)
          %w[subject preheader].each do |field|
            error = assert_raises(Mcp::Tool::ArgumentError) { Update.new.invoke(arguments: {"id" => campaign.id, field => "New"}, context: @ctx) }
            assert_match(/only be changed in a draft/, error.message)
          end
          assert_equal "As seen", campaign.reload.subject

          campaign.update!(status: "draft", scheduled_for: nil)
          Update.new.invoke(arguments: {"id" => campaign.id, "subject" => "New"}, context: @ctx)
          assert_equal "New", campaign.reload.subject
        end

        test "an email that gets scheduled while an agent is changing it keeps its words" do
          blocks = JSON.parse(file_fixture("email_blocks/shop.json").read)
          campaign = @team.campaigns.create!(subject: "As seen", body_blocks: blocks)
          # The tool has read a draft. A person schedules it before the tool saves.
          read = @team.campaigns.find(campaign.id)
          campaign.update_columns(status: "scheduled", scheduled_for: 1.day.from_now)
          found = Object.new
          found.define_singleton_method(:find_by!) { |**| read }
          team = Object.new
          team.define_singleton_method(:campaigns) { found }

          assert_raises(Mcp::Tool::ArgumentError) do
            Update.new.call(arguments: {"id" => campaign.id, "subject" => "New"}, context: Struct.new(:team).new(team))
          end
          assert_equal "As seen", campaign.reload.subject
        end

        test "a failed campaign can still be edited before it is resumed" do
          campaign = @team.campaigns.create!(subject: "Typo", body_markdown: "Body", status: "failed")

          Update.new.invoke(arguments: {"id" => campaign.id, "subject" => "Fixed"}, context: @ctx)

          assert_equal "Fixed", campaign.reload.subject
        end

        test "updates subject" do
          result = Update.new.invoke(
            arguments: {"id" => @campaign.id, "subject" => "Updated Subject"},
            context: @ctx
          )
          assert_equal "Updated Subject", result[:campaign][:subject]
          assert_equal "Updated Subject", @campaign.reload.subject
        end

        test "updates body_markdown" do
          result = Update.new.invoke(
            arguments: {"id" => @campaign.id, "body_markdown" => "New body"},
            context: @ctx
          )
          assert_equal "New body", result[:campaign][:body_markdown]
        end

        test "updates plain_text_only" do
          result = Update.new.invoke(
            arguments: {"id" => @campaign.id, "plain_text_only" => true},
            context: @ctx
          )
          assert_equal true, result[:campaign][:plain_text_only]
          assert @campaign.reload.plain_text_only?
        end

        test "raises RecordNotFound for campaign on another team" do
          other_team = create(:team)
          other = other_team.campaigns.create!(subject: "Other", status: "draft", body_markdown: "body")
          assert_raises(ActiveRecord::RecordNotFound) do
            Update.new.invoke(arguments: {"id" => other.id, "subject" => "Hacked"}, context: @ctx)
          end
        end

        test "refuses to edit the email a sequence step sends" do
          step = create(:sequence, team: @team).steps.create!(delay_minutes: 0, subject: "Welcome", body_markdown: "Step copy")

          error = assert_raises(ActiveRecord::RecordInvalid) do
            Update.new.invoke(arguments: {"id" => step.campaign_id, "body_markdown" => "Changed"}, context: @ctx)
          end

          assert_match(/Edit the step instead/, error.message)
          assert_equal "Step copy", step.campaign.reload.body_markdown
        end

        test "raises RecordInvalid when clearing subject" do
          assert_raises(ActiveRecord::RecordInvalid) do
            Update.new.invoke(arguments: {"id" => @campaign.id, "subject" => ""}, context: @ctx)
          end
        end

        test "editing a scheduled campaign puts it back to draft" do
          campaign = @team.campaigns.create!(subject: "Approved", body_markdown: "Approved body", status: "scheduled", scheduled_for: 1.day.from_now)

          result = Update.new.invoke(arguments: {"id" => campaign.id, "body_markdown" => "Edited"}, context: @ctx)

          campaign.reload
          assert_equal "draft", campaign.status
          assert_equal "draft", result[:campaign][:status]
        end

        test "changing only scheduled_for keeps a scheduled campaign scheduled" do
          campaign = @team.campaigns.create!(subject: "Approved", body_markdown: "Body", status: "scheduled", scheduled_for: 1.day.from_now)

          Update.new.invoke(arguments: {"id" => campaign.id, "scheduled_for" => 3.days.from_now.iso8601}, context: @ctx)

          assert_equal "scheduled", campaign.reload.status
        end

        test "rejects a scheduled_for that isn't a datetime as invalid arguments" do
          tool = Update.new
          ["not-a-date", ""].each do |value|
            error = assert_raises(Mcp::Tool::ArgumentError, value.inspect) do
              tool.invoke(arguments: {"id" => @campaign.id, "subject" => "Changed", "scheduled_for" => value}, context: @ctx)
            end
            assert_equal "scheduled_for must be ISO8601", error.message
          end
          assert_equal "Original", @campaign.reload.subject
        end
      end
    end
  end
end
