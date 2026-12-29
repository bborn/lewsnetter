# frozen_string_literal: true

require "test_helper"
require "ripper"

# Reads the code in app/ for our name, because no test renders every page. Use
# Brand.name instead, or add an entry here saying why the brand can't apply.
class BrandScanTest < ActiveSupport::TestCase
  # [files, text allowed in them, reason]
  ALLOWED = [
    ["app/**/*", /lewsnetter-rails/, "published gem"],
    ["app/**/*", /LEWSNETTER_[A-Z_]+/, "existing settings of this app and of the gem"],
    ["app/views/account/developers/show.html.erb",
      %r{LewsnetterRails|acts_as_lewsnetter_subscriber|Lewsnetter::UserMapper|config/initializers/lewsnetter\.rb|app/models/lewsnetter/user_mapper\.rb},
      "class and file names in the gem's setup code"],
    ["app/{services,views/account/email_sending}/**/*", /lewsnetter-(default|events|ses-(bounces|complaints|deliveries))/,
      "configuration set, event destinations and topics that exist in customers' AWS accounts"],
    ["app/views/account/email_sending_setup/_step_credentials.html.erb", /lewsnetter-ses\b/, "AWS user name earlier customers were told to create"],
    ["app/services/campaign_renderer.rb", /data-lewsnetter-hp/, "marks the hidden link in emails already sent"],
    ["app/services/campaign_renderer.rb", /lewsnetter-body-|lewsnetter_(escape|neutralize_markdown)/, "internal names, gone before the email is sent"],
    ["app/controllers/legal_controller.rb", /Lewsnetter|@lewsnetter\.dev/, "legal pages, not branded yet"],
    ["app/views/legal/*", /lewsnetter/i, "legal pages, not branded yet"],
    ["app/views/public/home/index.html.erb", /Lewsnetter/, "marketing page, not branded yet"]
  ].freeze

  test "nothing in app/ names Lewsnetter outside the allowlist" do
    used = Set.new
    found = files.flat_map do |file|
      rules = ALLOWED.select { |glob, _, _| File.fnmatch?(glob, file, File::FNM_PATHNAME | File::FNM_EXTGLOB) }
      without_comments(file).each_line.with_index(1).filter_map do |line, number|
        next unless line.match?(/lewsnetter/i)

        rest = rules.reduce(line) { |text, rule| text.gsub(rule[1]) { used << rule && "" } }
        "#{file}:#{number}: #{line.strip.truncate(120)}" if rest.match?(/lewsnetter/i)
      end
    end

    assert_empty found, "Use Brand.name, or add these to ALLOWED with a reason:\n#{found.join("\n")}\n"
    assert_empty ALLOWED - used.to_a, "These ALLOWED entries match nothing any more"
  end

  test "comments are skipped, but not text that looks like one" do
    assert_equal "a\n\n\nb", strip_erb("a<%# Lewsnetter\n\n%>\nb")
    ruby = "x = 1 # Lewsnetter\ny = <<~TEXT\n  # Lewsnetter\nTEXT\n"
    assert_equal "x = 1 \ny = <<~TEXT\n  # Lewsnetter\nTEXT\n", strip_ruby(ruby)
  end

  private

  # Images aside, everything we wrote. app/assets/builds is generated.
  def files
    Dir.chdir(Rails.root) { Dir.glob("app/**/*").select { |f| File.file?(f) && !f.start_with?("app/assets/") } }
  end

  # Line numbers stay as they were.
  def without_comments(file)
    source = Rails.root.join(file).read
    case File.extname(file)
    when ".rb", ".jbuilder", ".builder" then strip_ruby(source)
    when ".erb" then strip_erb(source)
    else source
    end
  end

  def strip_ruby(source)
    Ripper.lex(source).map { |_, type, text|
      %i[on_comment on_embdoc_beg on_embdoc on_embdoc_end].include?(type) ? "\n" * text.count("\n") : text
    }.join
  end

  def strip_erb(source)
    source.gsub(/<%#.*?%>/m) { |comment| "\n" * comment.count("\n") }
  end
end
