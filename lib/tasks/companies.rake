namespace :companies do
  desc "Strip HTML from existing company names (DRY_RUN=false to write; TEAM_ID=n to limit)"
  task strip_html: :environment do
    dry_run = ENV.fetch("DRY_RUN", "true") != "false"
    scope = Company.all
    scope = scope.where(team_id: ENV["TEAM_ID"]) if ENV["TEAM_ID"].present?

    changed = 0
    scope.where("name LIKE '%<%' OR name LIKE '%>%' OR name LIKE '%&%'").find_each do |company|
      cleaned = StripsHtml.sanitize(company.name)
      next if cleaned == company.name

      changed += 1
      puts "company ##{company.id} (team #{company.team_id}): #{company.name.inspect} -> #{cleaned.inspect}"
      next if dry_run

      # A name that is nothing but markup would be blank; keep the row valid.
      cleaned = company.external_id.presence || "Company #{company.id}" if cleaned.blank?
      company.update_columns(name: cleaned, updated_at: Time.current)
    end
    puts "#{dry_run ? "Would change" : "Changed"} #{changed} compan#{(changed == 1) ? "y" : "ies"}#{" (dry run)" if dry_run}"
  end
end
