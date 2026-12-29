# Per-team switch for the block email editor. Off by default; flip with
# `team.update!(email_builder_enabled: true)` (console or Avo).
class AddEmailBuilderEnabledToTeams < ActiveRecord::Migration[8.1]
  def change
    add_column :teams, :email_builder_enabled, :boolean, null: false, default: false
  end
end
