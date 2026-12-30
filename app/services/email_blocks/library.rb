# frozen_string_literal: true

module EmailBlocks
  # The templates a new email can start from. Each is a file in
  # lib/email_library/templates: its words and blocks, and the look it has for a
  # team with no colors of its own. Photos are in public/email-templates.
  # Drawings are SVGs whose colors are names (`$hot`), painted for each brand by
  # app/javascript/email_blocks/library.js. SOURCES.md there says where every
  # picture is from.
  module Library
    ROOT = Rails.root.join("lib/email_library")
    PHOTOS = Rails.public_path.join("email-templates")
    # PICTURES in library.js, and the picture's name.
    PICTURE = %r{https://templates\.invalid/([\w-]+)}
    # Twice as wide as an email, for sharp screens.
    PNG = "$stdout.binmode; $stdout.write Vips::Image.thumbnail_buffer($stdin.binmode.read, 1200).pngsave_buffer(palette: true, compression: 9)"
    PNG_SECONDS = 15
    STARTS_AN_HOUR = 60

    Template = Struct.new(:id, :title, :family, :purpose, :for, :subject, :preheader, :source, keyword_init: true)

    module_function

    def all
      @all ||= ROOT.glob("templates/*.json").map { |file| [file.basename(".json").to_s, JSON.parse(file.read)] }.sort_by { |_, t| t["order"] }.map do |id, t|
        Template.new(id: id, source: t.slice("look", "shape", "blocks"), **t.slice("title", "family", "purpose", "for", "subject", "preheader").symbolize_keys)
      end.freeze
    end

    def find(id) = all.find { |template| template.id == id }

    def purposes = all.map(&:purpose).uniq

    def senders = all.flat_map(&:for).uniq

    # Fills `campaign`, a new one, from the template and saves it. Its pictures
    # become the team's own, so the email keeps them whatever happens to the
    # template. They are kept for good, so everything else is checked first.
    # Without a subject or preview text it gets the template's.
    def start(campaign, template)
      if too_many?(campaign.team)
        campaign.errors.add(:base, "That's #{STARTS_AN_HOUR} emails from templates in an hour. Try again later, or copy one you have.")
        return false
      end
      reply = in_brand(template, campaign.team)
      campaign.subject = campaign.subject.presence || template.subject
      campaign.preheader = campaign.preheader.presence || template.preheader
      campaign.body_blocks = reply.fetch("doc")
      return false unless campaign.valid?

      urls = Hash.new { |known, name| known[name] = keep_picture(name, reply.fetch("drawings")[name], campaign.team) }
      campaign.body_blocks = JSON.parse(campaign.body_blocks.to_json.gsub(PICTURE) { urls[$1] })
      # Before the save opens a transaction, because the rules run in Node.
      campaign.valid? && campaign.save
    end

    # The whole email as this team would send it. A frame shows it. One is kept
    # for each team and template: a new look replaces it, because nothing clears
    # old files out of the cache.
    def preview(template, team)
      Rails.cache.fetch(["email-template", template.id, team.id], version: look_key(template, team), expires_in: 1.week) do
        reply = in_brand(template, team)
        html = Campaign.new(team: team, subject: template.subject, preheader: template.preheader, body_blocks: reply.fetch("doc")).then do |campaign|
          CampaignRenderer.new(campaign: campaign, subscriber: Subscriber.new(team: team, email: "preview@example.com", name: "Sam", custom_attributes: {})).call.html
        end
        html.gsub(PICTURE) do
          svg = reply.fetch("drawings")[$1]
          svg ? "data:image/svg+xml;base64,#{Base64.strict_encode64(svg)}" : "/email-templates/#{$1}.jpg"
        end
      end
    end

    # Changes when a preview would.
    def look_key(template, team)
      Digest::SHA256.hexdigest([template.source, EmailBlocks.brand_for(team), UnsubscribeUrlHelper.host_for(team: team), drawings].to_json)
    end

    def in_brand(template, team)
      Compiler.call({action: "start_from", template: template.source, brand: EmailBlocks.brand_for(team), drawings: drawings}, source: template.source)
    end

    def drawings = @drawings ||= ROOT.glob("drawings/*.svg").to_h { |file| [file.basename(".svg").to_s, file.read] }.freeze

    # One count for people and agents.
    def too_many?(team)
      Rails.cache.increment("email-templates/started/#{team.id}", 1, expires_in: 1.hour).to_i > STARTS_AN_HOUR
    end

    # The address of the team's copy. The same picture in the same colors is
    # kept once.
    def keep_picture(name, svg, team)
      photo = PHOTOS.join("#{name}.jpg").binread unless svg
      made_from = "template/#{name}/#{Digest::SHA256.hexdigest(svg || photo)}"
      kept = team.email_images.find_by(made_from: made_from)
      return kept.public_url if kept

      bytes, type, ending = svg ? [png(svg), "image/png", "png"] : [photo, "image/jpeg", "jpg"]
      filename = "#{name}.#{ending}"
      # Uploaded before the row exists: a row whose file never arrived would be
      # found again by every later start.
      blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new(bytes), filename: filename, content_type: type, service_name: :email_media)
      begin
        team.email_images.create!(content_type: type, byte_size: bytes.bytesize, original_filename: filename, made_from: made_from, file: blob).public_url
      rescue ActiveRecord::RecordNotUnique
        blob.purge
        team.email_images.find_by!(made_from: made_from).public_url
      end
    end

    # In a process of its own, because Active Storage forbids libvips to read
    # SVG in this one. That protects us from people's uploads; these are our files.
    def png(svg, script: PNG)
      process = IO.popen([RbConfig.ruby, "-rvips", "-e", script], "r+b")
      bytes = Timeout.timeout(PNG_SECONDS) do
        process.write(svg)
        process.close_write
        process.read
      end
      raise Error, "a drawing couldn't be made" unless bytes.start_with?("\x89PNG".b)
      bytes
    rescue Timeout::Error, Errno::EPIPE
      raise Error, "a drawing couldn't be made in time"
    ensure
      if process
        begin
          Process.kill("KILL", process.pid)
        rescue Errno::ESRCH
          # It has finished.
        end
        process.close
      end
    end
  end
end
