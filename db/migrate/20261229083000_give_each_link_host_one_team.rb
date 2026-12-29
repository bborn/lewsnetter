# A link host belongs to the first team in the list that has it. Teams that
# share one from before keep their rows, marked as duplicates, so links in the
# emails they sent keep opening. The models aren't used, so this runs at any
# version, and the SQL goes through the connection, which keeps the hosts out
# of the deploy log.
class GiveEachLinkHostOneTeam < ActiveRecord::Migration[8.1]
  def up
    add_column :link_hosts, :duplicate, :boolean, default: false, null: false
    write_hosts_in_one_form
    add_missing_hosts
    mark_duplicates
    # The new one covers it.
    remove_index :link_hosts, name: "index_link_hosts_on_customer_host"
    add_index :link_hosts, :host, unique: true, where: "NOT duplicate", name: "index_link_hosts_on_owned_host"
  end

  def down
    remove_index :link_hosts, name: "index_link_hosts_on_owned_host"
    add_index :link_hosts, :host, unique: true, where: "customer_domain IS NOT NULL", name: "index_link_hosts_on_customer_host"
    remove_column :link_hosts, :duplicate
  end

  private

  # Two rows of one team that now say the same become one. A row of only dots
  # never was a host.
  def write_hosts_in_one_form
    rows.group_by { |_, team_id, host| [team_id, AllowedHosts.plain(host)] }.each do |(team_id, host), same|
      extra = if host.empty?
        same
      else
        team_id ? same.drop(1) : []
      end
      extra.each { |id, *| connection.execute("DELETE FROM link_hosts WHERE id = #{id}") }
      (same - extra).each do |id, _, old|
        connection.execute("UPDATE link_hosts SET host = #{quote(host)} WHERE id = #{id}") if old != host
      end
    end
  end

  # Saved by an older release while a deploy ran.
  def add_missing_hosts
    listed = rows.map { |_, team_id, host| [team_id, host] }
    (hosts_in_use - listed).each do |team_id, host|
      connection.execute("INSERT INTO link_hosts (team_id, host, created_at) VALUES (#{team_id}, #{quote(host)}, #{quote(Time.current)})")
    end
  end

  def mark_duplicates
    in_use = hosts_in_use
    rows.group_by(&:third).each_value do |(_, owner), *others|
      others.each do |id, team_id, host|
        connection.execute("UPDATE link_hosts SET duplicate = #{connection.quoted_true} WHERE id = #{id}")
        next unless team_id

        say "Team #{team_id}'s link host belongs to #{owner ? "team #{owner}" : "a deleted team"} already. Kept so its old links open" \
          "#{"; give team #{team_id} another one" if in_use.include?([team_id, host])}."
      end
    end
  end

  # The first row of a host keeps it. A name the app gave out comes before all.
  def rows
    connection.select_rows("SELECT id, team_id, host FROM link_hosts ORDER BY CASE WHEN customer_domain IS NULL THEN 1 ELSE 0 END, id")
  end

  def hosts_in_use
    connection.select_rows("SELECT team_id, unsubscribe_host FROM team_ses_configurations WHERE unsubscribe_host IS NOT NULL ORDER BY id")
      .map { |team_id, host| [team_id, AllowedHosts.plain(host)] }.reject { |_, host| host.empty? }
  end

  def quote(value) = connection.quote(value)
end
