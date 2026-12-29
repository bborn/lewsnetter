require "test_helper"
require "support/signup_forms"

# The brand kit's name and logo on a form's pages.
class SignupLogoTest < ActionDispatch::IntegrationTest
  include SignupForms

  PNG = Rails.root.join("test/fixtures/files/test-logo.png").binread

  def upload(team: @team, bytes: PNG, type: "image/png")
    image = EmailImage.new(team: team, content_type: type)
    image.file.attach(io: StringIO.new(bytes), filename: "logo", content_type: type, identify: false)
    image.save!
    image.public_url
  end

  def kit(**values)
    @team.brand_kit&.destroy!
    @team.reload.create_brand_kit!(name: "Harbor", **values)
  end

  def picture
    get path
    assert_response :success
    css_select(".name img").first
  end

  test "the logo is on the page, from the page's own address" do
    kit(logo_url: upload, logo_width: 300)
    img = picture
    assert_equal ["Harbor", "240"], [img["alt"], img["width"]]
    assert img["src"].start_with?("#{path}/logo?v="), img["src"]

    get img["src"]
    assert_equal ["image/png", PNG], [response.media_type, response.body.b]
    assert_equal "nosniff", response.headers["x-content-type-options"]
    assert_nil response.headers["set-cookie"]
    get img["src"], headers: {"If-None-Match" => response.headers["ETag"]}
    assert_response :not_modified
  end

  test "the name stands there without a logo, and for one that isn't an upload of the team's" do
    other = create(:team)
    [nil, "https://cdn.example/logo.png", "https://cdn.example/e/made-up", upload(team: other), upload(type: "image/svg+xml", bytes: "<svg/>"),
      upload(bytes: PNG + "0" * 1.megabyte)].each do |address|
      kit(logo_url: address)
      assert_nil picture, address.inspect
      assert_select ".name", "Harbor"
      get "#{path}/logo"
      assert_response :not_found
    end
  end

  test "on a dark page it takes the logo for dark backgrounds, or the name" do
    day = upload
    night = upload
    dark = {"colors" => {"canvas" => "#101418", "paper" => "#1b2126", "ink" => "#f4f4f5"}}
    kit(logo_url: day, logo_tone: "dark", look: dark)
    assert_nil picture
    kit(logo_url: day, logo_dark_url: night, logo_tone: "dark", look: dark)
    assert_equal EmailImage.find_by_token(night.split("/").last).file.blob.key, Signups::Logo.for(@team).blob.key
    assert picture
    kit(logo_url: day, logo_tone: "light")
    assert_nil picture
  end

  test "a draft has no logo on the web, only in the owner's preview" do
    kit(logo_url: upload)
    draft = signup_form
    get "#{path(draft)}/logo"
    assert_response :not_found
    html = Signups::Preview.new(draft).to_h.dig(:page, :html)
    assert_match %r{<img src="/e/[^"]+" alt="Harbor"}, html
  end
end
