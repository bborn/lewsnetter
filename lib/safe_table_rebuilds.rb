# frozen_string_literal: true

# Changing a column on SQLite often makes Rails copy the table, drop it and
# create it again. A drop deletes every row first, so with foreign keys on, the
# tables that point to it do what their ON DELETE says: rows lose their
# reference, or are deleted. Rails turns foreign keys off for that, but SQLite
# ignores it inside a transaction, and every migration runs in one.
#
# So a table that others react to is never dropped with foreign keys on. A
# migration that tries is rolled back and run again with foreign keys off from
# before its transaction. What it leaves must then have no new broken references.
module SafeTableRebuilds
  class ReferencesAtRisk < ActiveRecord::ActiveRecordError
    def initialize(table, others)
      super("Dropping #{table} with foreign keys on, which rebuilding it does too, would also delete or clear rows in " \
        "#{others.to_sentence}. In a migration, leave the transaction to Rails. To really delete #{table}, drop or change those first.")
    end
  end

  class BrokenReferences < ActiveRecord::ActiveRecordError
    def initialize(broken)
      super("The migration left rows that point to nothing: #{broken.map { |(from, to), count| "#{count} in #{from} (to #{to})" }.to_sentence}. " \
        "It ran without foreign keys, because it rebuilds or drops a table that others point to, so it has to clean up itself.")
    end
  end

  module Adapter
    # `force: :cascade` is how db/schema.rb replaces a whole database.
    def drop_table(*table_names, **options)
      unless options[:force] == :cascade || query_value("PRAGMA foreign_keys").to_i.zero?
        table_names.each do |table|
          others = tables_reacting_to(table)
          raise ReferencesAtRisk.new(table, others) if others.any?
        end
      end
      super
    end

    # Rows that point to nothing, counted by table and the table they point to.
    def broken_references
      select_rows(%(SELECT "table", parent, COUNT(*) FROM pragma_foreign_key_check GROUP BY 1, 2)).to_h { |from, to, count| [[from, to], count] }
    end

    private

    # Without an ON DELETE, SQLite only wants the rows back before the commit.
    def tables_reacting_to(table)
      select_values(<<~SQL)
        SELECT DISTINCT tables.name FROM sqlite_master AS tables JOIN pragma_foreign_key_list(tables.name) AS keys
        WHERE tables.type = 'table' AND LOWER(keys."table") = LOWER(#{quote(table.to_s)}) AND keys.on_delete <> 'NO ACTION'
        ORDER BY 1
      SQL
    end
  end

  module Migrator
    private

    def ddl_transaction(migration, &block)
      super
    rescue ReferencesAtRisk
      raise if !use_transaction?(migration) || connection.transaction_open?

      migration.announce("once more without foreign keys, so that no other table loses rows")
      connection.schema_cache.clear!
      before = connection.broken_references
      connection.disable_referential_integrity do
        super(migration) do
          block.call
          broken = connection.broken_references.select { |tables, count| count > before.fetch(tables, 0) }
          raise BrokenReferences.new(broken) if broken.any?
        end
      end
    end
  end
end
