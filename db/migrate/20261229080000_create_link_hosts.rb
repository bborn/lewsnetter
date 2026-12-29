# Every host a team's email links have used. Rows are only ever added: links in
# sent emails keep opening, and a name is never given to another team. A
# deleted team's rows stay, without the team.
class CreateLinkHosts < ActiveRecord::Migration[8.1]
  def up
    create_table :link_hosts do |t|
      t.string :host, null: false
      t.references :team, foreign_key: {on_delete: :nullify}, index: false
      # The CUSTOMER_DOMAIN this name was made under. Null for a team's own host.
      t.string :customer_domain
      t.datetime :created_at, null: false
      t.index [:team_id, :host], unique: true
      t.index :host
      t.index [:team_id, :customer_domain], unique: true, where: "customer_domain IS NOT NULL"
      t.index :host, unique: true, where: "customer_domain IS NOT NULL", name: "index_link_hosts_on_customer_host"
    end

    # The hosts in use today. The model isn't used, so this runs at any version.
    now = connection.quote(Time.current)
    execute <<~SQL
      INSERT INTO link_hosts (team_id, host, created_at)
      SELECT DISTINCT team_id, LOWER(TRIM(unsubscribe_host)), #{now}
      FROM team_ses_configurations
      WHERE TRIM(COALESCE(unsubscribe_host, '')) <> ''
    SQL
    report_clashes
  end

  def down
    drop_table :link_hosts
  end

  private

  # Saving such a host is refused from now on. What exists is kept as it is.
  def report_clashes
    select_rows("SELECT team_id, host FROM link_hosts ORDER BY team_id").each do |team_id, host|
      problem = AllowedHosts.taken_by_install(host)
      say "Team #{team_id}'s link host is #{problem}. Kept as it is; give the team another one." if problem
    end
  end
end
