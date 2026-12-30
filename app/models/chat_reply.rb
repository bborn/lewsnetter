# frozen_string_literal: true

# One reply of the agent that waits for a worker or runs in one (ChatReplyJob).
# The row is there from the moment a message, or an answer to a pending call, is
# taken until the reply ends or waits for another answer. The limits on how many
# run at once count these rows, so they hold across processes.
#
# Only the run that holds `run_token` may go on, tell the page anything and
# delete the row (Chats::Runner).
class ChatReply < ApplicationRecord
  PER_PERSON = 2
  PER_TEAM = 4
  # As many as the worker for replies has threads (config/queue.yml).
  AT_ONCE = 12
  # A worker that dies leaves no record of what its call cost, so a reply that
  # keeps killing its worker mustn't start again for ever.
  RUNS = 3
  # Over all its runs.
  LONGEST = 10.minutes

  belongs_to :chat
  belongs_to :user
  belongs_to :team
  # What the person said last. Not there yet while it is being saved.
  belongs_to :message, optional: true

  # Holds a place for a chat's next reply. Returns the row, or why there is no
  # room: :chat, :person, :team or :everyone.
  def self.take(chat, message: nil)
    transaction(requires_new: true) do
      # `running?` is a web process from before replies were jobs.
      next :chat if exists?(chat_id: chat.id) || chat.running?
      next :person if where(user_id: chat.user_id).count >= PER_PERSON
      next :team if where(team_id: chat.team_id).count >= PER_TEAM
      next :everyone if count >= AT_ONCE

      create!(chat: chat, user_id: chat.user_id, team_id: chat.team_id, message: message)
    end
  rescue ActiveRecord::RecordNotUnique
    :chat
  end

  # Names the turn, also after a restart or an answer.
  def turn = message_id.to_s

  # Makes the caller the one that runs the reply, unless somebody else is.
  def claim
    return if message_id.nil? || (run_token && !abandoned?)

    token = SecureRandom.hex(8)
    now = Time.current
    mine = self.class.where(id: id, run_token: run_token)
      .update_all(["run_token = ?, runs = runs + 1, claimed_at = ?, started_at = COALESCE(started_at, ?), updated_at = ?", token, now, now, now])
    reload if mine == 1
  end

  # Whether the run that holds it still does. Says it is alive, too.
  def hold = still_mine.update_all(claimed_at: Time.current) == 1

  # What a run needs to know while it goes on: nil when it lost the reply.
  def stopped_now = self.class.uncached { still_mine.pick(:stopped) }

  # Lets another run carry on. This one didn't die, so it doesn't count.
  def release = still_mine.update_all(["run_token = NULL, runs = runs - 1, updated_at = ?", Time.current])

  # Ends the reply. False when another run has it.
  def finish = still_mine.delete_all == 1

  def restarted? = started_at != claimed_at

  def worn_out? = runs > RUNS

  def too_long? = started_at && started_at <= LONGEST.ago

  # Whether nobody works on it, so it needs a job (UnfinishedRepliesJob).
  def forgotten?
    run_token ? abandoned? : updated_at <= 1.minute.ago
  end

  private

  def still_mine = self.class.where(id: id, run_token: run_token)

  # The chat's own claim says whether the run is dead. A run has none for a
  # moment at its start and between its steps.
  def abandoned?
    token, until_then = Chat.uncached { Chat.where(id: chat_id).pick(:claim_token, :claimed_until) }
    return claimed_at <= 1.minute.ago if token.nil?

    (until_then.nil? || until_then <= Time.current) && claimed_at <= 10.seconds.ago
  end
end
