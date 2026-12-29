# One row (JobWatch): since when background jobs have stood still, if they do.
class CreateJobWatches < ActiveRecord::Migration[8.1]
  def change
    create_table :job_watches do |t|
      t.datetime :reported_at
      t.string :problem
      t.timestamps
    end
  end
end
