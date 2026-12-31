# frozen_string_literal: true

require "test_helper"

class EmailBlocksLibraryTest < ActiveSupport::TestCase
  LIBRARY = EmailBlocks::Library
  # Soft and pale, near black, loud, almost no color, and a team without a brand.
  BRANDS = JSON.parse(Rails.root.join("test/fixtures/files/email_blocks/brands.json").read).merge("none" => nil).freeze

  # The cache outlives a test, and team ids start again in each.
  setup do
    Rails.cache.clear
    @team = create(:team)
  end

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
        # Links, the sender's address and the coupon's code are for the person to fill in.
        left = email.checks.reject { |c| c["legal"] || c["title"].match?(/has no (link|address)|sample code/) }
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

  def start(id = "class", team = @team, **attributes) = team.campaigns.new(**attributes).tap { |campaign| @started = LIBRARY.start(campaign, LIBRARY.find(id)) }

  test "the new email's pictures are the team's own, and kept once for the same colors" do
    campaign = start
    images = @team.email_images.order(:id).to_a
    assert campaign.persisted? && campaign.draft?
    assert_equal images.map(&:public_url).sort, EmailBlocks.pictures(campaign.body_blocks).sort
    assert_equal %w[image/jpeg image/png], images.map(&:content_type).sort
    images.each { |image| assert_operator image.byte_size, :<, 400.kilobytes }

    assert_no_difference("EmailImage.count") { start }
    brand(BRANDS["loud"])
    # The photo stays, the drawing is another one.
    assert_difference("EmailImage.count", 1) { start }
    assert_difference("EmailImage.count", 2) { start("class", create(:team)) }
  end

  test "an email that is refused leaves no pictures behind" do
    assert_no_difference(["EmailImage.count", "Campaign.count"]) do
      theirs = create(:team).sender_addresses.create!(email: "bob@example.com", name: "Bob", verified: true, ses_status: "verified")
      assert_predicate start(sender_address_id: theirs.id).errors, :any?
      refute @started
    end
  end

  test "a picture that couldn't be uploaded isn't found by the next start" do
    storage = ActiveStorage::Blob.services.fetch(:email_media)
    storage.define_singleton_method(:upload) { |*, **| raise IOError, "storage is away" }
    assert_no_difference(-> { EmailImage.count }) { assert_raises(IOError) { start } }
    storage.singleton_class.remove_method(:upload)

    start
    assert @started
    pictures = @team.email_images.to_a
    assert pictures.any?
    assert(pictures.all? { |picture| picture.file.blob.service.exist?(picture.file.key) })
  ensure
    storage.singleton_class.remove_method(:upload) if storage.singleton_methods(false).include?(:upload)
  end

  test "a team starts so many an hour, however it does" do
    Rails.cache.increment("email-templates/started/#{@team.id}", LIBRARY::STARTS_AN_HOUR - 1, expires_in: 1.hour)
    start
    assert @started
    assert_no_difference(["EmailImage.count", "Campaign.count"]) { assert_match(/in an hour/, start.errors.full_messages.to_sentence) }
    start("class", create(:team))
    assert @started
  ensure
    Rails.cache.clear
  end

  test "a drawing that takes too long is given up, and its process is gone" do
    original = LIBRARY::PNG_SECONDS
    silence_warnings { LIBRARY.const_set(:PNG_SECONDS, 2) }
    marker = "drawing_#{SecureRandom.hex(8)}"
    running = -> { system("pgrep", "-f", marker, out: File::NULL) }
    seen = false
    watcher = Thread.new { sleep 0.05 until (seen = running.call) }
    error = assert_raises(EmailBlocks::Error) { LIBRARY.png("<svg/>", script: "sleep # #{marker}") }
    assert_match(/in time/, error.message)
    assert seen, "the process was never there to end"
    refute running.call
  ensure
    watcher&.kill
    silence_warnings { LIBRARY.const_set(:PNG_SECONDS, original) }
  end

  test "teams that look the same don't share a preview, because their links differ" do
    teams = %w[one.example.com two.example.com].map do |host|
      create(:team, name: "Twins").tap { |team| (team.ses_configuration || team.build_ses_configuration).update!(unsubscribe_host: host) }
    end
    pages = teams.map { |team| LIBRARY.preview(LIBRARY.find("letter"), team.reload) }
    assert_includes pages.first, "one.example.com"
    assert_includes pages.last, "two.example.com"
    refute_includes pages.last, "one.example.com"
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
