# TurnSignUpFormsOnForEveryTeam rebuilt the teams table, and before
# SafeTableRebuilds that cleared the team of every link host and image there was.
# This gives back what can be told, changes nothing the second time, and does
# nothing on an install that wasn't hit. The models aren't used, so it runs at
# any version, and the SQL goes through the connection, which keeps the hosts out
# of the deploy log.
class GiveLinkHostsAndImagesTheirTeamsBack < ActiveRecord::Migration[8.1]
  TOKENS = %r{/e/([\w%=-]+)}
  # Where a team's emails and pages keep the addresses of their pictures.
  PLACES = {
    "campaigns" => %w[body_mjml body_html body_markdown body_blocks],
    "email_templates" => %w[mjml_body rendered_html],
    "sequence_steps" => %w[body_markdown],
    "brand_kits" => %w[logo_url logo_dark_url]
  }.freeze

  def up
    images = give_images_back
    hosts = give_hosts_back
    leftovers = remove_leftovers
    say "#{hosts} link hosts and #{images} images have their team again, #{leftovers} leftover rows removed" if [hosts, images, leftovers].any?(&:positive?)
  end

  # The rows are right either way.
  def down
  end

  private

  # An image belongs to the only team there is, or to the only one that uses it.
  def give_images_back
    # The upgrade cleared every image there was. One with an older image that has
    # a team lost its own when that team was deleted.
    lost = connection.select_values(<<~SQL)
      SELECT id FROM email_images WHERE team_id IS NULL
      AND id < COALESCE((SELECT MIN(id) FROM email_images WHERE team_id IS NOT NULL), id + 1)
    SQL
    return 0 if lost.empty?

    teams = connection.select_rows("SELECT id, created_at FROM teams LIMIT 2")
    owners = teams.one? ? made_since(teams.first.last, lost).index_with { [teams.first.first] } : teams_using(lost)
    owners.count do |image, users|
      next unless users.one?
      connection.update("UPDATE email_images SET team_id = #{users.first.to_i} WHERE id = #{image.to_i}")
    end
  end

  def made_since(time, images)
    connection.select_values("SELECT id FROM email_images WHERE created_at >= #{connection.quote(time)}") & images
  end

  def teams_using(images)
    users = Hash.new { |hash, image| hash[image] = Set.new }
    PLACES.each do |table, columns|
      from = (table == "sequence_steps") ? "sequence_steps JOIN sequences ON sequences.id = sequence_id" : table
      columns.each do |column|
        connection.select_values("SELECT id FROM #{table} WHERE #{column} LIKE '%/e/%'").each_slice(100) do |ids|
          connection.select_rows("SELECT team_id, #{column} FROM #{from} WHERE #{table}.id IN (#{ids.join(", ")})").each do |team, text|
            text.to_s.scan(TOKENS).flatten.uniq.each { |token| users[image_id(token)] << team }
          end
        end
      end
    end
    users.slice(*images)
  end

  # What EmailImage.find_by_token reads.
  def image_id(token)
    ActiveRecord.message_verifiers["active_record/signed_id"].verified(CGI.unescape(token), purpose: "email_image/email_image")
  end

  # To the one team that has the host in its settings. A host can't be saved
  # there while a deleted team has it, so this doesn't take one away.
  def give_hosts_back
    settings = connection.select_rows("SELECT team_id, unsubscribe_host FROM team_ses_configurations WHERE unsubscribe_host <> ''")
      .group_by { |_, host| AllowedHosts.plain(host) }.transform_values { |rows| rows.map(&:first).uniq }
    nobodys = connection.select_rows("SELECT MIN(id), host FROM link_hosts GROUP BY host HAVING COUNT(team_id) = 0")
    nobodys.count do |id, host|
      next unless settings[host]&.one?
      connection.update("UPDATE link_hosts SET team_id = #{settings[host].first.to_i}, duplicate = #{connection.quoted_false} WHERE id = #{id.to_i}")
      keep_open(host) if pictures_without_a_team?
      true
    end
  end

  # A row without a team, next to the team's own, keeps pictures without a team
  # open on the host. They can be in emails that were sent.
  def keep_open(host)
    connection.insert("INSERT INTO link_hosts (host, duplicate, created_at) VALUES (#{connection.quote(host)}, #{connection.quoted_true}, #{connection.quote(Time.current)})")
  end

  # Without such pictures the row has no use.
  def remove_leftovers
    return 0 if pictures_without_a_team?
    connection.delete("DELETE FROM link_hosts WHERE team_id IS NULL AND duplicate AND host IN (SELECT host FROM link_hosts WHERE team_id IS NOT NULL AND NOT duplicate)")
  end

  def pictures_without_a_team? = connection.select_value("SELECT COUNT(*) FROM email_images WHERE team_id IS NULL").to_i.positive?
end
