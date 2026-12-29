require "test_helper"

class TooLargeEmailTest < ActiveSupport::TestCase
  setup do
    @team = create(:onboarded_user).current_team
    @client, Rails.application.config.ses_client = Rails.application.config.try(:ses_client), :stub
    @sender = @team.sender_addresses.create!(email: "a@example.com", name: "A", verified: true)
    @people = 3.times.map { |i| @team.subscribers.create!(email: "s#{i}@example.com", external_id: "e#{i}", subscribed: true) }
  end

  teardown { Rails.application.config.ses_client = @client }

  def mjml(image_bytes)
    "<mjml><mj-body><mj-section><mj-column><mj-image src=\"data:image/png;base64,#{"A" * image_bytes}\" />" \
      "<mj-text>Hi#{EMAIL_FOOTER_MJML}</mj-text></mj-column></mj-section></mj-body></mjml>"
  end

  test "an email that is too large stops before anyone, says what to do, and goes out once it is smaller" do
    campaign = @team.campaigns.create!(subject: "Hi", body_mjml: mjml(1_200_000), sender_address: @sender, all_subscribers_confirmed: true)
    message = /MJML is 1\.2 MB, and the limit is 1 MB\. Make it shorter/
    assert_match message, CampaignSendCheck.new(campaign).problem

    result = SesSender.send_bulk(campaign: campaign, subscribers: @people)
    assert_equal [@people, [], [], false], [result.refused, result.failed, result.message_ids, result.retry_later]
    assert_match message, result.refusal
    assert_empty campaign.deliveries

    SendCampaignJob.perform_now(campaign.id)
    assert_equal "draft", campaign.reload.status
    assert_match message, campaign.unscheduled_reason
  end

  test "one person's details that make it too large stop the send there, and a resume finishes it" do
    @people.last.update!(custom_attributes: {"note" => "x" * 180_000})
    campaign = @team.campaigns.create!(subject: "Hi", body_mjml: mjml(10).sub("Hi", "Hi #{"{{note}}" * 7}"), sender_address: @sender, all_subscribers_confirmed: true)
    SendCampaignJob.perform_now(campaign.id)
    assert_equal ["failed", nil, 2], [campaign.reload.status, campaign.resume_at, campaign.deliveries.count]
    assert_match(/and the limit is 1 MB/, campaign.stats["blocked_reason"])

    campaign.update!(body_mjml: mjml(10))
    SendCampaignJob.perform_now(campaign.id, resume: true)
    assert_equal ["sent", 3], [campaign.reload.status, campaign.deliveries.where(status: "sent").count]
  end

  test "a sequence step that is too large waits without using up an attempt" do
    @team.update!(sequences_enabled: true)
    template = @team.email_templates.create!(name: "Large", mjml_body: mjml(1_200_000).sub("<mj-section>", "{{body}}<mj-section>"))
    sequence = create(:sequence, team: @team, sender_address: @sender, status: "active")
    step = sequence.steps.create!(delay_minutes: 0, subject: "One", body_markdown: "Hi", email_template: template)
    enrollment = sequence.enroll!(@people.first)
    SequenceStepSendJob.perform_now(enrollment.id, 0)
    assert_equal ["active", 0, 0, 0], [enrollment.reload.state, enrollment.current_step, enrollment.attempts, step.campaign.deliveries.count]
    assert_operator enrollment.next_send_at, :>, 50.minutes.from_now
    assert_match(/and the limit is 1 MB/, step.reload.sending_blocked_reason)
  end
end
