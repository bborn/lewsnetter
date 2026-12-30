require "test_helper"

# On a database of its own, because foreign keys can only be switched outside a
# transaction, and with Rails' own migrator.
class SafeTableRebuildsTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @folder = Dir.mktmpdir
    @base = ActiveRecord::Base.connection_db_config
    use ActiveRecord::DatabaseConfigurations::HashConfig.new("test", "primary", {adapter: "sqlite3", database: "#{@folder}/rebuilds.sqlite3"})
    db.create_table(:parents) { it.string :name, default: "old" }
    {forgets: :nullify, dies: :cascade, refuses: :restrict, waits: nil}.each do |name, on_delete|
      db.create_table(name) { it.references :parent, foreign_key: {on_delete:}.compact }
    end
    db.execute("INSERT INTO parents (id, name) VALUES (1, 'one'), (2, 'two')")
    %w[forgets dies refuses waits].each { |name| db.execute("INSERT INTO #{name} (parent_id) VALUES (1), (2)") }
    @rows = rows
  end

  teardown do
    use @base
    FileUtils.rm_rf(@folder)
  end

  test "a migration that rebuilds a table keeps every row that points to it" do
    runs = 0
    output = migrate do
      runs += 1
      execute "UPDATE parents SET name = name || '!'"
      change_column_default :parents, :name, from: "old", to: "new"
    end
    assert_equal @rows, rows
    assert_equal ["one!", "two!"], db.select_values("SELECT name FROM parents")
    assert_equal "new", db.columns(:parents).find { it.name == "name" }.default
    assert_equal 2, runs
    assert_includes output, "once more without foreign keys"
    assert_equal 1, db.query_value("PRAGMA foreign_keys")
    assert_equal ["1"], versions
  end

  test "so does one that does it by hand, or adds a foreign key" do
    migrate do
      create_table(:copies) { it.string :name }
      execute "INSERT INTO copies SELECT * FROM parents"
      drop_table :parents
      rename_table :copies, :parents
    end
    assert_equal @rows, rows
    assert_equal 2, db.select_value("SELECT COUNT(*) FROM parents")

    migrate(2) { add_reference :parents, :wait, foreign_key: true }
    assert_equal @rows, rows
  end

  test "a table that nothing reacts to is rebuilt as always" do
    runs = 0
    migrate do
      runs += 1
      change_column_null :waits, :parent_id, false
    end
    assert_equal [1, @rows], [runs, rows]
  end

  test "a migration that leaves rows pointing to nothing is undone" do
    before = tables
    error = assert_raises(StandardError) { migrate { drop_table :parents } }
    assert_match(/rows that point to nothing: 2 in dies \(to parents\)/, error.message)
    assert_equal [before, @rows, []], [tables, rows, versions]
    assert_equal 1, db.query_value("PRAGMA foreign_keys")
  end

  test "references that were broken before don't stop it" do
    db.disable_referential_integrity { db.execute("INSERT INTO waits (parent_id) VALUES (99)") }
    migrate { change_column_default :parents, :name, from: "old", to: "new" }
    assert_equal ["1"], versions
    error = assert_raises(StandardError) do
      migrate(2) do
        change_column_default :parents, :name, from: "new", to: "x"
        execute "DELETE FROM dies WHERE id = 2"
        execute "DELETE FROM parents WHERE id = 2"
      end
    end
    assert_match(/nothing: 1 in forgets \(to parents\), 1 in refuses \(to parents\), and 2 in waits/, error.message)
  end

  test "anywhere else in a transaction it is refused, and nothing is lost" do
    rebuild = -> { db.transaction { db.change_column_default(:parents, :name, "new") } }
    assert_match(/clear rows in dies, forgets, and refuses/, assert_raises(SafeTableRebuilds::ReferencesAtRisk, &rebuild).message)
    assert_raises(SafeTableRebuilds::ReferencesAtRisk) { db.drop_table(:parents) }
    assert_equal @rows, rows

    own = assert_raises(StandardError) { migrate(1, transaction: false) { transaction { change_column_default :parents, :name, "new" } } }
    assert_match(/leave the transaction to Rails/, own.message)
    assert_equal @rows, rows

    db.change_column_default(:parents, :name, "new")
    assert_equal @rows, rows, "without a transaction Rails does it right"
  end

  test "loading the schema over a database still works" do
    db.drop_table(:refuses)
    db.drop_table(:waits)
    db.create_table(:parents, force: :cascade) { it.string :name }
    assert_equal 0, db.select_value("SELECT COUNT(*) FROM parents")
  end

  # The two that lost rows before this.
  test "the shipped migrations keep link hosts, images and sign-ups" do
    db.create_table(:teams) { it.boolean :signup_forms_enabled, default: false, null: false }
    db.create_table(:sequences) { it.references :team, foreign_key: true }
    db.create_table(:signup_forms) { it.references :team, foreign_key: true }
    %w[link_hosts email_images].each { |name| db.create_table(name) { it.references :team, foreign_key: {on_delete: :nullify} } }
    db.create_table(:signups) do
      it.references :team, foreign_key: {on_delete: :cascade}
      it.references :signup_form, foreign_key: {on_delete: :cascade}
    end
    db.execute("INSERT INTO teams (id) VALUES (7)")
    %w[signup_forms link_hosts email_images].each { |name| db.execute("INSERT INTO #{name} (id, team_id) VALUES (3, 7)") }
    db.execute("INSERT INTO signups (id, team_id, signup_form_id) VALUES (5, 7, 3)")

    capture_io do
      %w[20261229230500 20261229233000].each do |version|
        FileUtils.cp(Dir[Rails.root.join("db/migrate/#{version}_*.rb")].sole, @folder)
      end
      ActiveRecord::MigrationContext.new(@folder).migrate
    end
    assert_equal [[7, 1]], db.select_rows("SELECT id, signup_forms_enabled FROM teams")
    assert_equal [[3, 7]], db.select_rows("SELECT id, team_id FROM link_hosts")
    assert_equal [[3, 7]], db.select_rows("SELECT id, team_id FROM email_images")
    assert_equal [[5, 7, 3]], db.select_rows("SELECT id, team_id, signup_form_id FROM signups")
    assert db.column_exists?(:signup_forms, :sequence_id)
  end

  private

  def use(config) = ActiveRecord::Base.establish_connection(config)

  def db = ActiveRecord::Base.lease_connection

  def rows = %w[forgets dies refuses waits].index_with { |name| db.select_rows("SELECT id, parent_id FROM #{name} ORDER BY id") }

  def tables = db.select_values("SELECT sql FROM sqlite_master WHERE sql LIKE '%parent%' ORDER BY 1")

  def versions = db.table_exists?("schema_migrations") ? db.select_values("SELECT version FROM schema_migrations ORDER BY 1") : []

  # What the block does is the migration.
  def migrate(version = 1, transaction: true, &steps)
    migration = Class.new(ActiveRecord::Migration[8.1]) do
      disable_ddl_transaction! unless transaction
      define_method(:up) { instance_exec(&steps) }
    end
    pool = ActiveRecord::Base.connection_pool
    pool.schema_migration.create_table
    pool.internal_metadata.create_table
    capture_io { ActiveRecord::Migrator.new(:up, [migration.new("Step#{version}", version)], pool.schema_migration, pool.internal_metadata, version).migrate }.first
  end
end
