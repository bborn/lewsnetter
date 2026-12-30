module CampaignStartHelper
  # Starts a campaign the main way: in the email editor, or in the Markdown form
  # for a team without it. The editor makes the draft first, so that one posts.
  def start_campaign_button(label, team, **options)
    return link_to(label, [:new, :account, team, :campaign], **options) unless team.email_builder_enabled?

    button_to label, editor_account_team_campaigns_path(team), form: {class: "inline-block", data: {turbo: false}}, **options
  end
end
