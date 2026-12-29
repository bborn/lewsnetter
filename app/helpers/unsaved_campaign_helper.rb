# The campaign editor keeps unsaved text in the browser tab. See
# app/javascript/controllers/unsaved_campaign_controller.js.
module UnsavedCampaignHelper
  FIELDS = %w[subject preheader body_markdown body_mjml plain_text_only email_template_id segment_id sender_address_id scheduled_for].freeze

  # Per person, team and campaign, so nobody else signing in on the same tab
  # is shown the text.
  def unsaved_campaign_key(campaign, team)
    [current_user.to_param, team.to_param, campaign.persisted? ? campaign.to_param : "new"].join(":")
  end

  # For the campaign form. An email made of blocks has an editor of its own that
  # saves by itself, and a campaign that is going out can't be changed.
  def unsaved_campaign_data(campaign, team)
    return {} unless keep_unsaved_campaign?(campaign)

    {
      controller: "unsaved-campaign",
      action: "input->unsaved-campaign#keep change->unsaved-campaign#keep markdown-editor:change->unsaved-campaign#keep",
      unsaved_campaign_key_value: unsaved_campaign_key(campaign, team),
      unsaved_campaign_user_value: current_user.to_param,
      unsaved_campaign_version_value: unsaved_campaign_version(campaign),
      unsaved_campaign_failed_value: campaign.errors.any?
    }
  end

  def keep_unsaved_campaign?(campaign)
    !campaign.body_blocks? && !campaign.status_in_database.in?(%w[sending sent sequence])
  end

  private

  # Changes when any field in the form is saved with another value. Not
  # updated_at, which also changes for things the form doesn't show.
  def unsaved_campaign_version(campaign)
    Digest::SHA256.hexdigest(FIELDS.map { |field| campaign.attribute_in_database(field) }.to_json)
  end
end
