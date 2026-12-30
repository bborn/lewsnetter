# frozen_string_literal: true

require "test_helper"

module Mcp
  module Tools
    module Subscribers
      # Issue #300: only `subscribers_update`, one person at a time, resubscribes.
      class NeverResubscribesTest < ActiveSupport::TestCase
        setup do
          @user = create(:onboarded_user)
          @team = @user.current_team
          @ctx = Mcp::Tool::Context.new(user: @user, team: @team)
          @reader = @team.subscribers.create!(email: "reader@example.com", external_id: "u-1", subscribed: false, unsubscribed_at: 1.day.ago)
        end

        test "subscribers_create leaves them unsubscribed, and says so" do
          result = invoke(Create, "email" => "reader@example.com", "external_id" => "u-1", "name" => "Jane", "subscribed" => true)

          assert_equal [true, true], result.values_at(:upserted, :left_unsubscribed)
          assert_equal [false, "Jane"], result[:subscriber].values_at(:subscribed, :name)
          refute @reader.reload[:subscribed]
        end

        test "subscribers_bulk_upsert leaves them unsubscribed, and counts them" do
          result = invoke(BulkUpsert, "records" => [
            {"email" => "reader@example.com", "external_id" => "u-1", "subscribed" => true},
            {"email" => "reader@example.com"},
            {"email" => "other@example.com", "subscribed" => true}
          ])

          assert_equal({created: 2, updated: 1, left_unsubscribed: 2, errors: []}, result)
          assert_equal ["other@example.com"], @team.subscribers.subscribed.map(&:email)
        end

        test "subscribers_update resubscribes one person" do
          invoke(Update, "id" => @reader.id, "subscribed" => true)
          assert @reader.reload[:subscribed]
          assert_nil @reader.unsubscribed_at
        end

        test "somebody taken off with subscribers_update stays off" do
          @reader.update!(subscribed: true, unsubscribed_at: nil)
          invoke(Update, "id" => @reader.id, "subscribed" => false)
          assert @reader.reload.unsubscribed_at

          assert_equal 1, invoke(BulkUpsert, "records" => [{"email" => "reader@example.com", "external_id" => "u-1", "subscribed" => true}])[:left_unsubscribed]
        end

        private

        def invoke(tool, arguments) = tool.new.invoke(arguments: arguments, context: @ctx)
      end
    end
  end
end
