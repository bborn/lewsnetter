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
    WIDTH = 1200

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

    # The content of a new email. Its pictures become the team's own, so the
    # email keeps them whatever happens to the template.
    def start(template, team)
      reply = in_brand(template, team)
      urls = {}
      doc = with_pictures(reply.fetch("doc")) { |name| urls[name] ||= keep_picture(name, reply.fetch("drawings")[name], team) }
      {subject: template.subject, preheader: template.preheader, body_blocks: doc}
    end

    # The whole email as this team would send it. A frame shows it.
    def preview(template, team)
      Rails.cache.fetch(["email-template", template.id, look_key(template, team)], expires_in: 1.week) do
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
      Digest::SHA256.hexdigest([template.source, EmailBlocks.brand_for(team), drawings].to_json)
    end

    def in_brand(template, team)
      Compiler.call({action: "start_from", template: template.source, brand: EmailBlocks.brand_for(team), drawings: drawings}, source: template.source)
    end

    def drawings = @drawings ||= ROOT.glob("drawings/*.svg").to_h { |file| [file.basename(".svg").to_s, file.read] }.freeze

    def with_pictures(doc) = JSON.parse(doc.to_json.gsub(PICTURE) { yield $1 })

    def keep_picture(name, svg, team)
      bytes, type, ending = svg ? [png(svg), "image/png", "png"] : [PHOTOS.join("#{name}.jpg").binread, "image/jpeg", "jpg"]
      image = team.email_images.new(content_type: type, byte_size: bytes.bytesize, original_filename: "#{name}.#{ending}")
      image.file.attach(io: StringIO.new(bytes), filename: "#{name}.#{ending}", content_type: type)
      image.save!
      image.public_url
    end

    # In a process of its own, because Active Storage forbids libvips to read
    # SVG in this one. That protects us from people's uploads; these are our files.
    def png(svg)
      script = "$stdout.binmode; $stdout.write Vips::Image.thumbnail_buffer($stdin.binmode.read, #{WIDTH}).pngsave_buffer(palette: true, compression: 9)"
      bytes, error, status = Open3.capture3(RbConfig.ruby, "-rvips", "-e", script, stdin_data: svg, binmode: true)
      raise Error, "a drawing couldn't be made: #{error.lines.last}" unless status.success? && bytes.start_with?("\x89PNG".b)
      bytes
    end
  end
end
