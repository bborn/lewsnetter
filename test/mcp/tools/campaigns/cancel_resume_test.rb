# frozen_string_literal: true

require "test_helper"

module Mcp
  module Tools
    module Campaigns
      class CancelResumeTest < ActiveSupport::TestCase
        setup do
          @user = create(:onboarded_user)
          @team = @user.current_team
          @campaign = @team.campaigns.create!(subject: "Stopped", plain_text_only: true, body_markdown: "Hello#{EMAIL_FOOTER}", all_subscribers_confirmed: true)
          @campaign.update_columns(status: "failed", resume_at: 5.minutes.from_now)
        end

        def cancel(campaign = @campaign, user: @user)
          CancelResume.new.invoke(arguments: {"id" => campaign.id}, context: Mcp::Tool::Context.new(user: user, team: @team))
        end

        test "a stopped send no longer carries on by itself" do
          result = cancel
          assert_equal [true, nil, "failed"], [result[:canceled], result[:campaign][:resume_at], result[:campaign][:status]]
          assert_nil @campaign.reload.resume_at
        end

        test "says so when the send has already carried on" do
          @campaign.update_columns(status: "sending")
          assert_equal false, cancel[:canceled]
          assert @campaign.reload.resume_at
        end

        test "raises RecordNotFound for a campaign on another team" do
          other = create(:team).campaigns.create!(subject: "Other", body_markdown: "body")
          other.update_columns(status: "failed", resume_at: 5.minutes.from_now)
          assert_raises(ActiveRecord::RecordNotFound) { cancel(other) }
          assert other.reload.resume_at
        end

        test "someone who may only look can't" do
          reader = create(:onboarded_user)
          create(:membership, team: @team, user: reader, role_ids: [])
          assert_raises(CanCan::AccessDenied) { cancel(user: reader) }
          assert @campaign.reload.resume_at
        end
      end
    end
  end
end
