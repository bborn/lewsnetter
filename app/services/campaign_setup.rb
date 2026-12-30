# frozen_string_literal: true

# What a team still has to set up before a campaign can go out, each with the
# page where that is done. It asks CampaignSendCheck, which is what refuses the
# send, so a page never promises something the send then refuses.
class CampaignSetup
  # `url` is nil for someone who may not do it.
  Step = Data.define(:key, :text, :url)

  # `may` answers whether the person can do something, like Ability#can?.
  def initialize(campaign, routes:, may:)
    @campaign = campaign
    @team = campaign.team
    @routes = routes
    @may = may
  end

  def steps
    @steps ||= [plan, ses, verified_sender || sender, address].compact
  end

  # Whether a test can go out. It needs no postal address, and while no sender
  # is chosen it comes from one of the team's (Team#usual_sender).
  def test? = steps.all? { |step| step.key.in?(%i[address sender]) }

  private

  def plan
    return if @team.sending_paid_for?
    step(:plan, "choose a plan", @routes.account_team_billing_subscriptions_path(@team), manages_sending?)
  end

  def ses
    return if CampaignSendCheck.ses_ready?(@team)
    step(:ses, "connect Amazon SES", @routes.account_team_setup_email_sending_path(@team), manages_sending?)
  end

  def verified_sender
    return if @campaign.sender_address || @campaign.valid_sender_addresses.exists?
    step(:verify, "verify a sender address", @routes.account_team_sender_addresses_path(@team), @may.call(:create, SenderAddress.new(team: @team)))
  end

  def sender
    return unless CampaignSendCheck.sender_problem(@campaign)
    step(:sender, "choose who it’s from", @routes.edit_account_campaign_path(@campaign, anchor: "campaign_sender_address_id"), @may.call(:update, @campaign))
  end

  # A Markdown campaign can carry an address of its own, so only the send can
  # tell. A Footer block shows the saved one and nothing else.
  def address
    return unless @campaign.body_blocks? && @campaign.marketing? && CampaignSendCheck.saved_address(@campaign).blank?
    step(:address, "add your postal address", @routes.account_team_email_sending_path(@team), manages_sending?)
  end

  def step(key, text, url, allowed) = Step.new(key:, text:, url: (url if allowed))

  def manages_sending? = @may.call(:update, Team::SesConfiguration.new(team: @team))
end
