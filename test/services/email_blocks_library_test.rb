# frozen_string_literal: true

require "test_helper"

class EmailBlocksLibraryTest < ActiveSupport::TestCase
  LIBRARY = EmailBlocks::Library
  # Soft and pale, near black, loud, almost no color, and a team without a brand.
  BRANDS = JSON.parse(Rails.root.join("test/fixtures/files/email_blocks/brands.json").read).merge("none" => nil).freeze

  setup { @team = create(:team) }

  def brand(look)
    @team.brand_kit&.destroy!
    @team.reload
    @team.create_brand_kit!(look: look) if look
  end

  test "every template is a sound email in every brand, light and dark" do
    BRANDS.each do |name, look|
      brand(look)
      LIBRARY.all.each do |template|
        reply = LIBRARY.in_brand(template, @team)
        email = EmailBlocks.compile_doc(reply.fetch("doc"), team: @team, subject: template.subject)
        # Links and the sender's address are for the person to fill in.
        left = email.checks.reject { |c| c["legal"] || c["title"].match?(/goes nowhere/) }
        assert_empty left, "#{template.id} in #{name}"
        assert_operator email.html.bytesize, :<, EmailBlocks::GMAIL_CUTS_AT * 0.7, template.id
        reply["drawings"].each { |drawing, svg| refute_match(/\$[a-z]/, svg, drawing) }
      end
    end
  end

  test "a brand's colors win, and a team without any gets the template's" do
    festival = LIBRARY.find("festival")
    brand(BRANDS["loud"])
    reply = LIBRARY.in_brand(festival, @team)
    assert_nil reply["doc"]["theme"]["colors"]
    assert_includes reply["drawings"]["festival"], "#e4002b"

    brand(nil)
    reply = LIBRARY.in_brand(festival, @team)
    assert_equal festival.source["look"]["colors"], reply["doc"]["theme"]["colors"]
    refute_includes reply["drawings"]["festival"], "#e4002b"
  end

  test "a band in a main color neither light nor dark gives way to the accent" do
    band = ->(look) { brand(BRANDS[look]) && LIBRARY.in_brand(LIBRARY.find("festival"), @team)["doc"]["blocks"].first(3).map { |b| b["style"]["bg"] } }
    assert_equal %w[accent] * 3, band.call("pale")
    assert_equal %w[primary] * 3, band.call("loud")
  end

  test "the new email's pictures are the team's own" do
    content = LIBRARY.start(LIBRARY.find("class"), @team)
    images = @team.email_images.order(:id).to_a
    assert_equal images.map(&:public_url).sort, EmailBlocks.pictures(content[:body_blocks]).sort
    assert_equal %w[image/jpeg image/png], images.map(&:content_type).sort
    images.each { |image| assert_operator image.byte_size, :<, 400.kilobytes }
    assert @team.campaigns.create!(content).draft?
  end

  test "a preview carries its drawings and finds its photos" do
    html = LIBRARY.preview(LIBRARY.find("class"), @team)
    refute_includes html, "templates.invalid"
    assert_includes html, "data:image/svg+xml;base64,"
    assert_includes html, "/email-templates/garden-spores.jpg"
    assert_includes html, @team.name
  end

  test "every picture is there, described and listed with its source, and the words are plain" do
    listed = LIBRARY::ROOT.join("SOURCES.md").read
    LIBRARY.all.each do |template|
      json = template.to_h.to_json
      refute_match(/[—–]|lorem/i, json, template.id)
      json.scan(LIBRARY::PICTURE).flatten.each do |name|
        next if LIBRARY.drawings[name]
        assert_path_exists LIBRARY::PHOTOS.join("#{name}.jpg")
        assert_includes listed, "| #{name} |"
      end
    end
    assert_equal LIBRARY::PHOTOS.glob("*").map { |f| f.basename(".jpg").to_s }.sort, listed.scan(/^\| ([a-z]+-[\w-]+) \|/).flatten.sort
  end
end
