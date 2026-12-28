# Why a sequence's emails are waiting: set when SesSender refuses a step (no
# unsubscribe link, no postal address, no SES), cleared by the next step that
# goes out. The sequence page and the MCP sequence tools show it.
class AddSendingBlockedReasonToSequences < ActiveRecord::Migration[8.1]
  def change
    add_column :sequences, :sending_blocked_reason, :text
  end
end
