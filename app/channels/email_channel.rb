# frozen_string_literal: true

# Tells an open email editor that an agent changed the email, in its own panel
# or through MCP. The message says which version there is now, and the editor
# fetches it like any other page would, so nothing of the email travels here.
class EmailChannel < ApplicationCable::Channel
  def self.stream_key(campaign) = campaign.to_gid_param

  # `turn` is the turn of the chat in the editor that did it, if one did.
  def self.changed(campaign, label:, turn: nil)
    broadcast_to(stream_key(campaign), {type: "changed", revision: EmailBlocks::Autosave.revision(campaign), label: label, turn: turn})
  rescue => e
    # The edit is saved. The editor finds out at its next save.
    Rails.logger.error("[email channel] #{e.class}: #{e.message}")
  end

  def subscribed
    @campaign_id = params[:campaign_id]
    return reject unless allowed?

    stream_from(self.class.broadcasting_for(self.class.stream_key(campaign)), coder: ActiveSupport::JSON) do |message|
      # A socket stays open after someone leaves the team.
      allowed? ? transmit(message) : stop_all_streams
    end
  end

  private

  def campaign = Campaign.find_by(id: @campaign_id)

  def allowed?
    campaign = self.campaign
    campaign.present? && campaign.team.email_builder_enabled? && Ability.new(User.find(current_user.id)).can?(:update, campaign)
  end
end
