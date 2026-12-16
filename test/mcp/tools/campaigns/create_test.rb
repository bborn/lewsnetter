# frozen_string_literal: true

require "test_helper"

module Mcp
  module Tools
    module Campaigns
      class CreateTest < ActiveSupport::TestCase
        setup do
          @user = create(:onboarded_user)
          @team = @user.current_team
          @ctx = Mcp::Tool::Context.new(user: @user, team: @team)
        end

        test "creates a draft campaign with body_markdown" do
          result = Create.new.invoke(
            arguments: {"subject" => "My Newsletter", "body_markdown" => "## Hello\n\nWorld"},
            context: @ctx
          )
          assert_equal "My Newsletter", result[:campaign][:subject]
          assert_equal "draft", result[:campaign][:status]
          assert @team.campaigns.exists?(result[:campaign][:id])
        end

        test "persists optional fields" do
          result = Create.new.invoke(
            arguments: {
              "subject" => "Test",
              "body_markdown" => "body",
              "preheader" => "Read this"
            },
            context: @ctx
          )
          assert_equal "Read this", result[:campaign][:preheader]
        end

        test "raises RecordInvalid when subject is missing (schema guard)" do
          assert_raises(Mcp::Tool::ArgumentError) do
            Create.new.invoke(arguments: {"body_markdown" => "body"}, context: @ctx)
          end
        end

        test "raises RecordInvalid when no body source is provided" do
          assert_raises(ActiveRecord::RecordInvalid) do
            Create.new.invoke(arguments: {"subject" => "No body"}, context: @ctx)
          end
        end

        test "creates a plain_text_only campaign" do
          result = Create.new.invoke(
            arguments: {
              "subject" => "Plain",
              "body_markdown" => "Just text",
              "plain_text_only" => true
            },
            context: @ctx
          )
          assert_equal true, result[:campaign][:plain_text_only]
          assert Campaign.find(result[:campaign][:id]).plain_text_only?
        end

        test "campaign is scoped to the calling team" do
          result = Create.new.invoke(
            arguments: {"subject" => "Scoped", "body_markdown" => "text"},
            context: @ctx
          )
          campaign = Campaign.find(result[:campaign][:id])
          assert_equal @team.id, campaign.team_id
        end

        test "rejects a scheduled_for that isn't a datetime as invalid arguments" do
          tool = Create.new
          ["not-a-date", ""].each do |value|
            error = assert_raises(Mcp::Tool::ArgumentError, value.inspect) do
              tool.invoke(arguments: {"subject" => "Hi", "body_markdown" => "Body", "scheduled_for" => value}, context: @ctx)
            end
            assert_equal "scheduled_for must be ISO8601", error.message
          end
          assert_equal 0, @team.campaigns.where(subject: "Hi").count

          result = Chats::ToolAdapter.adapt(Create, context: @ctx).new
            .call("subject" => "Hi", "body_markdown" => "Body", "scheduled_for" => "not-a-date")
          assert_equal({error: "Invalid arguments: scheduled_for must be ISO8601"}, result)
        end
      end
    end
  end
end
