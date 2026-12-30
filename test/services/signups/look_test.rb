require "test_helper"

class Signups::LookTest < ActiveSupport::TestCase
  setup do
    Rails.cache.clear
    @team = create(:team)
  end

  test "a team without a brand kit has the plain look, which is what the kit's rules give" do
    assert_equal Signups::Look::PLAIN.values, Signups::Look::PLAIN.keys.map { Signups::Look.for(@team)[it] }
    @team.create_brand_kit!(name: "Only a name")
    assert_equal "#1f2937", Signups::Look.for(@team)[:primary]
    # The same with a kit that says what is plain already.
    @team.brand_kit.update!(look: {"colors" => {"primary" => "#1f2937"}})
    look = Signups::Look.for(@team)
    assert_equal Signups::Look::PLAIN.except(:field), Signups::Look::PLAIN.keys.index_with { look[it] }.except(:field)
  end

  test "the brand kit's colors, fonts and button" do
    @team.create_brand_kit!(look: {"colors" => {"primary" => "#2f5d46"}, "fonts" => {"heading" => "Georgia"}, "button" => {"radius" => 0}})
    css = Signups::Look.for(@team).css
    ["--primary:#2f5d46;", "--on-primary:#ffffff;", "--heading-font:Georgia, 'Times New Roman', serif;", "--radius:0px;"].each { assert_includes css, it }
  end

  test "a font of ours is loaded from the page's own host" do
    @team.create_brand_kit!(look: {"fonts" => {"heading" => "Fraunces", "body" => "Instrument Sans"}})
    look = Signups::Look.for(@team)
    assert_match(Signups::Look::FACES, look[:font_faces])
    assert_includes look.css, "--heading-font:Fraunces, Georgia, 'Times New Roman', serif;"
    files = look.css.scan(%r{url\((/fonts/[^)]+)\)}).flatten
    assert_equal 8, files.uniq.size
    files.each { |file| assert Rails.root.join("lib/email_fonts/files", File.basename(file)).exist?, file }
    refute_includes Signups::Look.plain.css, "@font-face"
  end

  test "every font can be used on a page" do
    names = Rails.root.join("app/javascript/email_blocks/font_files.js").read.scan(/^  "([^"]+)"/).flatten
    assert_equal 11, names.size
    names.each do |name|
      style = EmailBlocks::Compiler.call({action: "form_style", brand: {fonts: {heading: name, body: name}}}, source: name).fetch("style")
      assert_match Signups::Look::FACES, style["font_faces"]
      assert_match Signups::Look::FONT, style["body_font"]
      assert_includes Mcp::Tool::BlockEmails::LOOK.to_s, name
    end
  end

  test "nothing but colors, fonts and sizes gets into a page, whatever is saved" do
    kit = @team.create_brand_kit!(look: {"colors" => {"primary" => "#2f5d46"}})
    ["</style><script>x</script>", "red;background:url(//evil.example)", "#fff\"onclick=\"x", "#2f5d46\n}"].each do |bad|
      kit.look = {"colors" => {"primary" => bad}}
      assert_not kit.valid?, bad
      [{"colors" => {"primary" => bad}}, {"colors" => {"line" => bad}}, {"fonts" => {"heading" => bad}}, {"headingWeight" => bad}, {"button" => {"radius" => bad}}].each do |look|
        kit.update_columns(look: look)
        looks = Signups::Look.for(Team.find(@team.id))
        Signups::Look::PLAIN.each_key { |name| assert_match Signups::Look::ALLOWED.fetch(name, Signups::Look::COLOR), looks[name].to_s, "#{look} #{name}" }
      end
    end
  end

  test "when the colors can't be picked the page is plain, and it tries again next time" do
    @team.create_brand_kit!(look: {"colors" => {"primary" => "#2f5d46"}})
    original = EmailBlocks::Compiler.method(:call)
    EmailBlocks::Compiler.define_singleton_method(:call) { |*, **| raise EmailBlocks::Worker::Unavailable, "down" }
    assert_equal "#1f2937", Signups::Look.for(@team)[:primary]
    EmailBlocks::Compiler.define_singleton_method(:call, original)
    assert_equal "#2f5d46", Signups::Look.for(@team)[:primary]
  ensure
    EmailBlocks::Compiler.define_singleton_method(:call, original) if original
  end
end
