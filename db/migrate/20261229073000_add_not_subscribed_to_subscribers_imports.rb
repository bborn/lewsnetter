class AddNotSubscribedToSubscribersImports < ActiveRecord::Migration[8.1]
  def change
    add_column :subscribers_imports, :not_subscribed_count, :integer, default: 0, null: false
    # How often each status we didn't recognise was in the file.
    add_column :subscribers_imports, :unknown_statuses, :json, default: {}, null: false
  end
end
