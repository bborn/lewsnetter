class Chat < ApplicationRecord
  acts_as_chat

  belongs_to :team
  belongs_to :user
  # Set when the chat is with the agent in the email editor (EmailBlocks::EditorChat).
  belongs_to :campaign, optional: true

  validates :team_id, presence: true
  validates :user_id, presence: true

  # Whether this person may still use the chat. Asked again all the time: they
  # can leave the team, or the team can lose the email, while a chat is open.
  def open_to?(user_id)
    self.user_id == user_id && self.class.uncached do
      Membership.exists?(team_id: team_id, user_id: user_id) &&
        !Team.find(team_id).deleting? &&
        (campaign_id.nil? || EmailBlocks::EditorChat.new(self).open?)
    end
  end

  # Waiting for a worker or running. `running?` alone misses the first.
  def replying? = ChatReply.exists?(chat_id: id) || running?

  # `messages` is provided by acts_as_chat (has_many :messages, ordered by
  # created_at). Use the first user message's content as a human label.
  def derived_title
    title.presence ||
      messages.where(role: "user").first&.content&.truncate(60).presence ||
      "New conversation"
  end
end
