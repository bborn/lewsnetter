module CampaignStartHelper
  # Starts a campaign the main way: by picking what the email starts from, or in
  # the Markdown form for a team without the email editor.
  def start_campaign_button(label, team, **options)
    link_to label, team.email_builder_enabled? ? new_editor_account_team_campaigns_path(team) : [:new, :account, team, :campaign], **options
  end
end
