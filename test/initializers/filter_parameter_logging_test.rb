# frozen_string_literal: true

require "test_helper"
require "active_storage/service/s3_service"

class FilterParameterLoggingTest < ActionDispatch::IntegrationTest
  setup do
    @image = create(:team).email_images.new(content_type: "image/png", byte_size: 123, original_filename: "test-logo.png")
    @image.file.attach(io: file_fixture("test-logo.png").open, filename: "test-logo.png", content_type: "image/png")
    @image.save!
    @token = @image.signed_id(purpose: EmailImage::SIGNED_ID_PURPOSE)
  end

  test "an image on the local disk: neither address can be read from the log" do
    log = log_of { get "/e/#{@token}" }
    assert_response :found
    location = response.location

    assert_includes log, 'Started GET "/e/[FILTERED]"'
    assert_includes log, "Redirected to http://www.example.com/rails/active_storage/disk/[FILTERED]/test-logo.png"
    assert_no_signature log

    log = log_of { get location }
    assert_response :success
    assert_includes log, 'Started GET "/rails/active_storage/disk/[FILTERED]/test-logo.png"'
    assert_no_signature log
  end

  test "an image in a bucket: the log keeps the host and path, not the signature" do
    with_bucket { @log = log_of { get "/e/#{@token}" } }
    assert_match(/X-Amz-Signature=\h{64}/, response.location)

    redirect = @log[/Redirected to (\S+)/, 1]
    assert redirect.start_with?("https://storage.example.com/acme-media/#{@image.file.key}?"), redirect
    assert_includes redirect, "X-Amz-Expires="
    assert_includes redirect, "X-Amz-Signature=[FILTERED]"
    assert_includes redirect, "X-Amz-Credential=[FILTERED]"
    assert_no_signature @log
    refute_includes @log, "made-up-key"
  end

  test "Active Storage's own links" do
    path = rails_blob_path(@image.file, disposition: "inline")
    log = log_of { get path }
    assert_response :found
    assert_match(%r{Started GET "/rails/active_storage/blobs/redirect/\[FILTERED\]/test-logo.png}, log)
    assert_no_signature log
  end

  test "other addresses are logged as they are" do
    log = log_of { get "/account/teams?page=2--draft" }
    assert_includes log, 'Started GET "/account/teams?page=2--draft"'
    assert_includes log, "Redirected to http://www.example.com/users/sign_in"
  end

  private

  def assert_no_signature(log)
    refute_match(/--\h{40}/, log)
    refute_match(/Signature=\h/, log)
  end

  # What production writes: info and up.
  def log_of
    out = StringIO.new
    logger = ActiveSupport::Logger.new(out, level: :info)
    Rails.logger.broadcast_to(logger)
    yield
    out.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  # Signs like the real thing, without a network call.
  def with_bucket
    s3 = ActiveStorage::Service.configure(:bucket, {bucket: {service: "S3", bucket: "acme-media", region: "auto",
                                                             endpoint: "https://storage.example.com", force_path_style: true, access_key_id: "made-up-key", secret_access_key: "made-up"}})
    disk = ActiveStorage::Blob.services.fetch(:email_media)
    disk.define_singleton_method(:url) { |key, **options| s3.url(key, **options) }
    yield
  ensure
    disk.singleton_class.remove_method(:url)
  end
end
