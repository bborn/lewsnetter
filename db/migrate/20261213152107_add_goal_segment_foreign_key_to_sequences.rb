class AddGoalSegmentForeignKeyToSequences < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      UPDATE sequences SET goal_segment_id = NULL
      WHERE goal_segment_id IS NOT NULL AND goal_segment_id NOT IN (SELECT id FROM segments)
    SQL
    add_foreign_key :sequences, :segments, column: :goal_segment_id, on_delete: :nullify
  end

  def down
    remove_foreign_key :sequences, column: :goal_segment_id
  end
end
