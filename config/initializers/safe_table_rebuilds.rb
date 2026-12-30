# A migration can't clear or delete rows in other tables by changing a column.
# See lib/safe_table_rebuilds.rb.
require Rails.root.join("lib/safe_table_rebuilds")

ActiveSupport.on_load(:active_record_sqlite3adapter) { prepend SafeTableRebuilds::Adapter }
ActiveSupport.on_load(:active_record) { ActiveRecord::Migrator.prepend SafeTableRebuilds::Migrator }
