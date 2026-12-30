# Every team has the email editor. `email_builder_enabled` stays to turn it off
# for one. New teams get it from Team, so the column keeps its old default:
# changing that would make SQLite copy and drop the teams table.
class TurnTheEmailEditorOnForEveryTeam < ActiveRecord::Migration[8.1]
  def up
    execute "UPDATE teams SET email_builder_enabled = #{connection.quoted_true}"
  end

  # The teams that had it before aren't known any more, and an email that was
  # made in the editor opens there either way.
  def down
  end
end
