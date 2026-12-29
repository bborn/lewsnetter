# frozen_string_literal: true

require "test_helper"
require "open3"
require "tmpdir"

class ServiceSettingsTest < ActiveSupport::TestCase
  KEYS = [*ServiceSettings::SYSTEM_MAIL.values, *ServiceSettings::UPLOADS.values,
    "SUPPORT_EMAIL", "LITESTREAM_REPLICA_BUCKET", "LITESTREAM_REPLICA_ENDPOINT"].freeze

  # Every value a message must not repeat has "s3cret" in it.
  MAIL = {
    "SYSTEM_MAIL_ACCESS_KEY_ID" => "s3cret-mail-key",
    "SYSTEM_MAIL_SECRET_ACCESS_KEY" => "s3cret-mail-secret",
    "SYSTEM_MAIL_REGION" => "eu-west-1",
    "SUPPORT_EMAIL" => "help@acme.example"
  }.freeze
  # Characters that mean something in YAML, ERB or JSON.
  AWKWARD_SECRET = %q(s3cret: #"'%>&\\{x})
  UPLOADS = {
    "UPLOADS_ACCESS_KEY_ID" => "s3cret-uploads-key",
    "UPLOADS_SECRET_ACCESS_KEY" => AWKWARD_SECRET,
    "UPLOADS_ENDPOINT" => "https://storage.acme.example",
    "UPLOADS_BUCKET" => "acme-uploads",
    "UPLOADS_EMAIL_MEDIA_BUCKET" => "acme-email-media"
  }.freeze
  SAVED = {
    system_mail: {access_key_id: "saved-mail-key", secret_access_key: "saved-mail-secret", region: "us-west-2"},
    cloudflare: {r2_uploads: {access_key_id: "saved-key", secret_access_key: "saved-secret",
                              bucket: "saved-bucket", endpoint: "https://saved.example"}}
  }.freeze
  # The hosted app's Cloudflare account and buckets.
  HOSTED_STORAGE = /407493dfba8306ff79bb5cd68f609eb0|lewsnetter-(uploads|email-media)/

  setup do
    @original = ENV.to_h.slice(*KEYS)
    KEYS.each { |key| ENV.delete(key) }
    @credentials = Rails.application.credentials
    credentials({})
  end

  teardown do
    KEYS.each { |key| ENV[key] = @original[key] }
    Rails.application.credentials = @credentials
    FileUtils.rm_rf(@credentials_dir) if @credentials_dir
  end

  test "with nothing set there is no account for email or uploads" do
    ServiceSettings.validate!
    assert_nil ServiceSettings.system_mail
    assert_nil ServiceSettings.uploads
  end

  test "email and uploads read their settings" do
    ENV.update(MAIL.merge(UPLOADS))
    ServiceSettings.validate!

    assert_equal({region: "eu-west-1", access_key_id: "s3cret-mail-key", secret_access_key: "s3cret-mail-secret"},
      ServiceSettings.system_mail)
    assert_equal({access_key_id: "s3cret-uploads-key", secret_access_key: AWKWARD_SECRET,
                  endpoint: "https://storage.acme.example", bucket: "acme-uploads",
                  email_media_bucket: "acme-email-media"}, ServiceSettings.uploads)
  end

  test "settings win over the whole credentials group" do
    credentials(SAVED)
    ENV.update(MAIL.except("SYSTEM_MAIL_REGION").merge(UPLOADS))

    assert_equal "us-east-1", ServiceSettings.system_mail[:region]
    refute_match(/saved/, [ServiceSettings.system_mail, ServiceSettings.uploads].inspect)
  end

  test "credentials still work on their own" do
    credentials(SAVED)
    ServiceSettings.validate!

    assert_equal SAVED[:system_mail], ServiceSettings.system_mail
    assert_equal SAVED[:cloudflare][:r2_uploads].merge(email_media_bucket: "lewsnetter-email-media"),
      ServiceSettings.uploads
  end

  test "a missing setting is named and never filled in from credentials" do
    [{}, SAVED].each do |saved|
      credentials(saved)
      (MAIL.keys - ["SYSTEM_MAIL_REGION"]).each { |name| assert_missing name, MAIL }
      UPLOADS.each_key { |name| assert_missing name, UPLOADS }
    end
  end

  test "a region with no keys is half set up" do
    ENV["SYSTEM_MAIL_REGION"] = "eu-west-1"
    error = assert_raises(ServiceSettings::InvalidSetting) { ServiceSettings.validate! }
    assert_match(/SYSTEM_MAIL_ACCESS_KEY_ID, SYSTEM_MAIL_SECRET_ACCESS_KEY, SUPPORT_EMAIL/, error.message)
  end

  test "SUPPORT_EMAIL alone sets up nothing and empty settings count as not set" do
    ENV.update(MAIL.merge(UPLOADS).transform_values { "" })
    ENV["SUPPORT_EMAIL"] = "help@acme.example"
    ServiceSettings.validate!
    assert_nil ServiceSettings.system_mail
    assert_nil ServiceSettings.uploads
  end

  test "an endpoint that isn't a URL is refused without repeating it" do
    ["s3cret.example", "s3cret not a url", "ftp://s3cret.example"].each do |endpoint|
      ENV.update(UPLOADS.merge("UPLOADS_ENDPOINT" => endpoint))
      error = assert_raises(ServiceSettings::InvalidSetting) { ServiceSettings.validate! }
      assert_match(/UPLOADS_ENDPOINT/, error.message)
      refute_match(/s3cret/, error.message)
    end
  end

  test "backups alone don't turn on uploads" do
    ENV["LITESTREAM_REPLICA_BUCKET"] = "acme-backups"
    ENV["LITESTREAM_REPLICA_ENDPOINT"] = "https://backups.acme.example"
    ServiceSettings.validate!
    assert_nil ServiceSettings.uploads
  end

  test "upload keys in credentials with no endpoint use the backups' endpoint or stop the boot" do
    credentials(cloudflare: {r2_uploads: {access_key_id: "s3cret-key", secret_access_key: "s3cret"}})
    error = assert_raises(ServiceSettings::InvalidSetting) { ServiceSettings.validate! }
    assert_match(/cloudflare\.r2_uploads\.endpoint/, error.message)
    refute_match(/s3cret/, error.message)

    ENV["LITESTREAM_REPLICA_ENDPOINT"] = "https://backups.acme.example"
    ServiceSettings.validate!
    assert_equal "https://backups.acme.example", ServiceSettings.uploads[:endpoint]
    assert_equal "lewsnetter-uploads", ServiceSettings.uploads[:bucket]
  end

  # These start the real app in production mode, side by side to save time.
  test "production boots without the credentials file" do
    boots = {
      settings: MAIL.merge(UPLOADS),
      backups_only: {"LITESTREAM_REPLICA_BUCKET" => "acme-backups"},
      half_mail: MAIL.except("SYSTEM_MAIL_SECRET_ACCESS_KEY"),
      half_uploads: UPLOADS.except("UPLOADS_BUCKET"),
      saved_without_endpoint: {"CREDENTIALS_DIR" => saved_credentials(r2_uploads: {access_key_id: "s3cret-key", secret_access_key: "s3cret"})}
    }.transform_values { |env| Thread.new { boot_production(env) } }.transform_values(&:value)

    result = boots[:settings].fetch(:result)
    assert_equal ["amazon", "ses_v2", "eu-west-1"], result.values_at("service", "mail", "region")
    assert_equal ["acme-uploads", "https://storage.acme.example", true], result["uploads"]
    assert_equal ["acme-email-media", "https://storage.acme.example", true], result["email_media"]
    refute_match(/s3cret/, boots[:settings][:log])

    result = boots[:backups_only].fetch(:result)
    assert_equal "local", result["service"]
    assert_equal %w[Disk Disk], result.values_at("uploads", "email_media")
    refute_match HOSTED_STORAGE, result["services"]
    assert_match(/Uploaded files are on the local disk/, boots[:backups_only][:log])

    {half_mail: "SYSTEM_MAIL_SECRET_ACCESS_KEY", half_uploads: "UPLOADS_BUCKET"}.each do |name, missing|
      refute boots[name][:ok], "#{name} should not boot"
      assert_match(/only half set up\. Missing: #{missing} \(/, boots[name][:log])
      refute_match(/s3cret/, boots[name][:log])
    end

    refute boots[:saved_without_endpoint][:ok]
    assert_match(/Add cloudflare\.r2_uploads\.endpoint/, boots[:saved_without_endpoint][:log])
    refute_match(/s3cret/, boots[:saved_without_endpoint][:log])
  end

  private

  def credentials(hash)
    Rails.application.credentials = ActiveSupport::InheritableOptions.new(hash)
  end

  def assert_missing(name, group)
    KEYS.each { |key| ENV.delete(key) }
    ENV.update(group.except(name))
    error = assert_raises(ServiceSettings::InvalidSetting, name) { ServiceSettings.validate! }
    assert_match(/Missing: #{name}\z/, error.message)
    refute_match(/s3cret|saved/, error.message)
  end

  # A made-up credentials file and its key, in a folder of their own.
  def saved_credentials(cloudflare)
    @credentials_dir = Dir.mktmpdir
    File.write("#{@credentials_dir}/master.key", ActiveSupport::EncryptedFile.generate_key)
    ActiveSupport::EncryptedConfiguration.new(config_path: "#{@credentials_dir}/credentials.yml.enc",
      key_path: "#{@credentials_dir}/master.key", env_key: "NOT_SET", raise_if_missing_key: true)
      .write({cloudflare: cloudflare}.deep_stringify_keys.to_yaml)
    @credentials_dir
  end

  # Without CREDENTIALS_DIR this points at a credentials file that isn't there,
  # so a developer's own config/master.key can't change the result.
  def boot_production(env)
    script = <<~RUBY
      require "./config/application"
      Rails.application.config.credentials.content_path = File.join(ENV.fetch("CREDENTIALS_DIR", "/nowhere"), "credentials.yml.enc")
      Rails.application.config.credentials.key_path = File.join(ENV.fetch("CREDENTIALS_DIR", "/nowhere"), "master.key")
      Rails.application.initialize!
      describe = lambda do |service|
        next "Disk" unless service.respond_to?(:bucket)
        config = service.client.client.config
        [service.bucket.name, config.endpoint.to_s, config.secret_access_key == ENV["UPLOADS_SECRET_ACCESS_KEY"]]
      end
      config = Rails.application.config
      puts "RESULT " + {
        service: config.active_storage.service,
        services: config.active_storage.service_configurations.to_s,
        uploads: describe.call(ActiveStorage::Blob.service),
        email_media: describe.call(ActiveStorage::Blob.services.fetch(:email_media)),
        mail: ActionMailer::Base.delivery_method,
        region: ActionMailer::Base.try(:ses_v2_settings)&.dig(:region)
      }.to_json
    RUBY
    base = ENV.to_h.keys.grep(/\A(RAILS_|SENTRY_|AWS_)/).to_h { |key| [key, nil] }
    base = base.merge(KEYS.to_h { |key| [key, nil] })
      .merge(ActiveRecordEncryptionKeys::ENV_NAMES.values.to_h { |key| [key, "s3cret-#{key}"] })
      .merge("RAILS_ENV" => "production", "SECRET_KEY_BASE" => "s3cret-made-up-" * 5, "AWS_EC2_METADATA_DISABLED" => "true")
    out, status = Open3.capture2e(base.merge(env), RbConfig.ruby, "-e", script, chdir: Rails.root.to_s)
    json = out[/^RESULT (.*)$/, 1]
    raise out if status.success? && json.nil?

    # The script prints the storage config itself, so leave its line out.
    {ok: status.success?, log: out.gsub(/^RESULT .*$/, ""), result: json && JSON.parse(json)}
  end
end
