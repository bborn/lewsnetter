# frozen_string_literal: true

require "test_helper"

module Mcp
  module Tools
    module Campaigns
      class SendTestTest < ActiveSupport::TestCase
        setup do
          @user = create(:onboarded_user)
          @team = @user.current_team
          @ctx = Mcp::Tool::Context.new(user: @user, team: @team)
          @campaign = @team.campaigns.create!(subject: "My Campaign", status: "draft", body_markdown: "Hello")
        end

        # Helper: temporarily replace SesSender.send_bulk with a block that returns fake_result.
        def with_ses_stub(message_ids:, failed: [])
          fake_result = SesSender::Result.new(message_ids: message_ids, failed: failed, suppressed: [])
          SesSender.singleton_class.class_eval do
            alias_method :_orig_send_bulk, :send_bulk
            define_method(:send_bulk) { |**_| fake_result }
          end
          yield
        ensure
          SesSender.singleton_class.class_eval do
            alias_method :send_bulk, :_orig_send_bulk
            remove_method :_orig_send_bulk
          end
        end

        test "sends to a teammate's recipient_email via SesSender" do
          teammate = create(:onboarded_user)
          create(:membership, team: @team, user: teammate)
          with_ses_stub(message_ids: ["mock-msg-1"]) do
            result = SendTest.new.invoke(
              arguments: {"id" => @campaign.id, "recipient_email" => teammate.email.upcase},
              context: @ctx
            )
            assert result[:sent]
            assert_equal teammate.email.downcase, result[:recipient_email]
            assert_equal ["mock-msg-1"], result[:message_ids]
            assert_empty result[:errors]
          end
        end

        test "defaults recipient_email to context.user.email" do
          with_ses_stub(message_ids: ["mock-id"]) do
            result = SendTest.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
            assert_equal @user.email, result[:recipient_email]
          end
        end

        test "does not persist [TEST] prefix to campaign subject" do
          with_ses_stub(message_ids: ["mock-id"]) do
            SendTest.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
          end
          assert_equal "My Campaign", @campaign.reload.subject
        end

        test "returns sent:false and errors when SesSender fails" do
          error_entry = {subscriber: nil, error: "render_failed: bad mjml"}
          with_ses_stub(message_ids: [], failed: [error_entry]) do
            result = SendTest.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
            refute result[:sent]
            assert_equal ["bad mjml"], result[:errors]
          end
        end

        test "reports suppression without attempting an SES request" do
          original_client_for = Ses::ClientFor.method(:call)
          client = Aws::SESV2::Client.new(region: "us-east-1", stub_responses: true)
          Ses::ClientFor.define_singleton_method(:call) { |_team, **| client }
          @campaign.update!(plain_text_only: true)
          @team.sender_addresses.create!(email: "ruth@example.com", verified: true)
          Suppression.suppress(team: @team, email: @user.email, reason: "manual")

          result = nil
          assert_no_difference ["Delivery.count", "Subscriber.count"] do
            result = SendTest.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
          end

          assert_empty client.api_requests
          assert_equal ["My Campaign", "draft"], @campaign.reload.values_at(:subject, :status)
          assert_equal @user.email, result[:recipient_email]
          assert_empty result[:message_ids]
          refute result[:sent], "unexpected result #{result.values_at(:sent, :message_ids, :errors).inspect}"
          assert_equal ["Recipient is on this team's suppression list."], result[:errors]
        ensure
          Ses::ClientFor.define_singleton_method(:call, original_client_for)
        end

        test "without a sender it says how to add one, with the link" do
          original_client_for = Ses::ClientFor.method(:call)
          client = Aws::SESV2::Client.new(region: "us-east-1", stub_responses: true)
          Ses::ClientFor.define_singleton_method(:call) { |_team, **| client }

          result = SendTest.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
          refute result[:sent]
          assert_equal 1, result[:errors].size
          assert_match(%r{\AAdd a sender address and confirm it, then send the test again\. That is done at \S*/account/teams/#{@team.to_param}/sender_addresses, }, result[:errors].first)
          assert_empty client.api_requests
        ensure
          Ses::ClientFor.define_singleton_method(:call, original_client_for)
        end

        test "does not report a successful send without a message ID" do
          [[], [nil]].each do |message_ids|
            with_ses_stub(message_ids: message_ids) do
              result = SendTest.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)

              refute result[:sent]
              assert_equal message_ids, result[:message_ids]
              assert_equal ["Test send did not return a message ID."], result[:errors]
            end
          end
        end

        test "raises RecordNotFound for campaign on another team" do
          other_team = create(:team)
          other = other_team.campaigns.create!(subject: "Other", status: "draft", body_markdown: "body")
          assert_raises(ActiveRecord::RecordNotFound) do
            SendTest.new.invoke(arguments: {"id" => other.id}, context: @ctx)
          end
        end

        test "refuses an address outside the team" do
          error = assert_raises(Mcp::Tool::ArgumentError) do
            SendTest.new.invoke(arguments: {"id" => @campaign.id, "recipient_email" => "outsider@example.net"}, context: @ctx)
          end
          assert_match(/members of this team/, error.message)
        end
      end
    end
  end
end
