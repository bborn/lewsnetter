# Why a sequence step's emails are waiting: set when SesSender refuses the
# email (no unsubscribe link, no postal address, no SES), cleared when the
# step sends or its email changes.
class AddSendingBlockedReasonToSequenceSteps < ActiveRecord::Migration[8.1]
  def change
    add_column :sequence_steps, :sending_blocked_reason, :text
  end
end
