# SES reports an out-of-office answer as a soft bounce, and that is how they
# were kept. The email did arrive, so the rows now say what new ones do.
#
# An address was suppressed when its last few emails all soft-bounced, and
# `source` is the kind of the newest. When that was an automatic reply, the
# address works. The person is still subscribed, so lifting is all it takes.
#
# Bounces of an unknown or general kind stay as they are: nobody can tell.
class CountAutomaticRepliesAsDelivered < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      DELETE FROM suppressions WHERE reason = 'repeated_soft_bounce' AND source = 'AutoReply'
    SQL
    execute <<~SQL
      UPDATE deliveries
      SET status = CASE status WHEN 'bounced' THEN 'delivered' ELSE status END,
          delivered_at = COALESCE(delivered_at, bounced_at),
          bounced_at = NULL, bounce_type = NULL, bounce_subtype = NULL
      WHERE bounce_type = 'Transient' AND bounce_subtype = 'AutoReply'
    SQL
  end

  # The rows are right either way.
  def down
  end
end
