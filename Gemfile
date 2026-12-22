# DEFAULT RAILS GEMS
# This section is something close to the default Rails Gemfile.
# Bullet Train updates the Ruby version. The comments in this section
# are from vanilla Rails.

source "https://rubygems.org"
git_source(:github) { |repo| "https://github.com/#{repo}.git" }

ruby(File.read(File.expand_path(".ruby-version", __dir__)))

# Bundle edge Rails instead: gem "rails", github: "rails/rails", branch: "main"
gem "rails", "~> 8.1.0"

# The modern asset pipeline for Rails [https://github.com/rails/propshaft]
gem "propshaft"

# Use SQLite as the database for Active Record (Rails 8 default).
# We deliberately deviate from Bullet Train's Postgres default to lean on
# Rails 8's SQLite-first model: one-file deploy, Litestream-to-S3 backup,
# and no Redis service in the OSS / self-host story.
gem "sqlite3", "~> 2.1"

# Use the Puma web server [https://github.com/puma/puma]
gem "puma", "~> 8.0"

# Bundle and transpile JavaScript [https://github.com/rails/jsbundling-rails]
gem "jsbundling-rails"

# Hotwire's SPA-like page accelerator [https://turbo.hotwired.dev]
gem "turbo-rails"

# Hotwire's modest JavaScript framework [https://stimulus.hotwired.dev]
gem "stimulus-rails"

# Bundle and process CSS [https://github.com/rails/cssbundling-rails]
gem "cssbundling-rails"

# Build JSON APIs with ease [https://github.com/rails/jbuilder]
gem "jbuilder"

# Use Redis adapter to run Action Cable in production
gem "redis", "~> 5.4.0"

# Use Kredis to get higher-level data types in Redis [https://github.com/rails/kredis]
# gem "kredis"

# Use Active Model has_secure_password [https://guides.rubyonrails.org/active_model_basics.html#securepassword]
# gem "bcrypt", "~> 3.1.7"

# Windows does not include zoneinfo files, so bundle the tzinfo-data gem
gem "tzinfo-data", platforms: %i[mingw mswin x64_mingw jruby]

# Reduces boot times through caching; required in config/boot.rb
gem "bootsnap", require: false

# Use Active Storage variants [https://guides.rubyonrails.org/active_storage_overview.html#transforming-images]
gem "image_processing", "~> 2.2"
# image_processing 2.x no longer pulls in a processor; Active Storage uses vips.
gem "ruby-vips", "~> 2.3"

# Active Storage on Cloudflare R2 (S3-compatible API).
gem "aws-sdk-s3", require: false

# A natural language date/time parser.
gem "chronic"

# Ruby 4 dropped `csv` from stdlib; pin the gem. Still needed for the campaign
# deliveries export (CSV.generate) — SmarterCSV only reads. `require: "csv"`
# is important — without it, files that `require "csv"` at load time hit
# `LoadError` because the `csv` constant isn't autoloaded into the
# controller/job process by Bundler.
gem "csv", require: "csv"

# Faster subscriber CSV imports: streams rows as hashes in chunked batches.
# Replaces stdlib CSV.foreach in ImportSubscribersJob (see issue #13).
gem "smarter_csv", "~> 1.17"

group :development, :test do
  # See https://guides.rubyonrails.org/debugging_rails_applications.html#debugging-with-the-debug-gem
  gem "debug", platforms: %i[mri mingw x64_mingw]

  # A gem for generating test coverage results in your browser.
  gem "simplecov", require: false
  gem "simplecov-json", require: false

  # Generate test objects.
  # 6.3.0 and 6.4.0 have a bug https://github.com/thoughtbot/factory_bot_rails/issues/433
  # And now 6.4.1 and 6.4.2 break some things: https://github.com/bullet-train-co/bullet_train-core/issues/707
  gem "factory_bot_rails", "~> 6.2", "!= 6.3.0", "!= 6.4.0", "!= 6.4.1", "!= 6.4.2"

  # In CI we use parallel tests to help increase test speed while keeping the number of
  # test runners down. You can tweak the workflow to adjust your parallelism as needed.
  gem "parallel_tests"
end

group :development do
  # Use console on exceptions pages [https://github.com/rails/web-console]
  gem "web-console"

  # Add speed badges [https://github.com/MiniProfiler/rack-mini-profiler]
  gem "rack-mini-profiler"

  # Speed up commands on slow machines / big apps [https://github.com/rails/spring]
  # gem "spring"

  # Generate a diagram of all the models in the app by running:
  # bundle exec erd
  gem "rails-erd"
end

group :test do
  # Use system testing [https://guides.rubyonrails.org/testing.html#system-testing]
  gem "capybara", "~> 3.39"

  # Synchronize Capybara commands with client-side JavaScript and AJAX requests to greatly improve
  # system test stability. Only works on the Selenium Driver though.
  gem "capybara-lockstep"

  # Selenium is the default default Capybara driver for system tests that ships with
  # Rails. Cuprite is an alternative driver that uses Chrome's native DevTools protocol
  # and offers improved speed and reliability, but only works with Chrome. If you want
  # to switch to Cuprite, you can comment out the `selenium-webdriver` gem
  # and uncomment the `cuprite` gem below. Bullet Train will automatically load
  # the correct configuration based on which gem is included.
  gem "selenium-webdriver"

  # gem "cuprite"
end

# BULLET TRAIN GEMS
# This section is the list of Ruby gems included by default for Bullet Train.

# We use a constant here so that we can ensure that all of the bullet_train-*
# packages are on the same version.
BULLET_TRAIN_VERSION = "1.45.1"

# Core packages.
gem "bullet_train", BULLET_TRAIN_VERSION
gem "bullet_train-super_scaffolding", BULLET_TRAIN_VERSION
gem "bullet_train-api", BULLET_TRAIN_VERSION
gem "bullet_train-outgoing_webhooks", BULLET_TRAIN_VERSION
gem "bullet_train-incoming_webhooks", BULLET_TRAIN_VERSION
gem "bullet_train-themes", BULLET_TRAIN_VERSION
gem "bullet_train-themes-light", BULLET_TRAIN_VERSION
gem "bullet_train-integrations", BULLET_TRAIN_VERSION
gem "bullet_train-integrations-stripe", BULLET_TRAIN_VERSION

# Billing — drop-in subscription support via Stripe. Open-source as of
# 2026; lives on GitHub (not RubyGems). See:
#   https://bullettrain.co/docs/billing/stripe
gem "bullet_train-billing", git: "https://github.com/bullet-train-pro/bullet_train-billing.git"
gem "bullet_train-billing-stripe", git: "https://github.com/bullet-train-pro/bullet_train-billing-stripe.git"

# Optional support packages.
gem "bullet_train-sortable", BULLET_TRAIN_VERSION
gem "bullet_train-obfuscates_id", BULLET_TRAIN_VERSION

# Core gems that are dependencies of gems listed above. Technically they
# shouldn't need to be listed here, but we list them so that we can keep
# version numbers in sync.
gem "bullet_train-fields", BULLET_TRAIN_VERSION
gem "bullet_train-has_uuid", BULLET_TRAIN_VERSION
gem "bullet_train-roles", BULLET_TRAIN_VERSION
gem "bullet_train-scope_validator", BULLET_TRAIN_VERSION
gem "bullet_train-super_load_and_authorize_resource", BULLET_TRAIN_VERSION
gem "bullet_train-themes-tailwind_css", BULLET_TRAIN_VERSION

gem "devise", "~> 5.0"
gem "devise-two-factor"
gem "rqrcode"

# Admin panel
gem "avo", ">= 3.1.7"

# Background processing.
# Rails 8 default — Solid Queue runs on a dedicated SQLite database (see
# config/database.yml). Sidekiq is kept in the bundle for now because
# Bullet Train's stock config references it; we just stop running the worker.
gem "solid_queue"

# Action Cable backed by SQLite — replaces Redis in development + production.
gem "solid_cable"

# Kept for now: Bullet Train still has Sidekiq hooks in some places. We
# switched ActiveJob to Solid Queue in config/environments/*.rb so Sidekiq
# is no longer the runtime queue; removal can happen as a follow-up commit.
gem "sidekiq"

# Protect the API routes via CORS
gem "rack-cors"

# Easy and automatic inline CSS for mailers
gem "premailer-rails"

group :development do
  # Open any sent emails in your browser instead of having to setup an SMTP trap.
  gem "letter_opener"

  # Ruby formatter. Try `standardrb --fix`.
  gem "standard"

  # Similar to standard for correcting format.
  gem "rails_best_practices"

  # Rails doesn't include this by default, but we depend on it.
  gem "foreman"

  # For colorizing text in command line scripts.
  gem "colorize"

  # derailed_benchmarks and stackprof are used to find opportunities for performance/memory improvements
  # See the derailed_benchmarks docs for details: https://github.com/zombocom/derailed_benchmarks
  gem "derailed_benchmarks"
  # stackprof has some native components and it may be harder to compile locally, so we leave it as optional
  # gem "stackprof"

  # Kamal 2 — container-based deploys to a Hetzner box (see initiatives/lewsnetter-v2/DEPLOY.md).
  gem "kamal", "~> 2.0"
end

group :test do
  gem "minitest"

  # Helps smooth over flakiness in system tests.
  gem "minitest-retry"

  # Better test output
  gem "minitest-reporters"

  # Interact with emails during testing.
  gem "capybara-email"

  # Write system tests by pointing and clicking in your browser.
  gem "magic_test"

  # Increase parallelism to run CI tests across multiple nodes
  # Note: You need to ensure that ENV["KNAPSACK_PRO_CI_NODE_INDEX"] is set if you want to use this.
  # See test/test_helper.rb for additional context around that env var.
  gem "knapsack_pro"
end

group :development, :test do
  # A great debugger.
  gem "pry"

  # Security scanners, run in CI (.github/workflows/security.yml).
  gem "bundler-audit", require: false
  gem "brakeman", require: false
end

group :production do
  # We suggest using Postmark for email deliverability.
  # gem "postmark-rails"

  # If you're hosting on Heroku, this service is highly recommended for autoscaling of dynos.
  # gem "rails_autoscale_agent"

  # Exception tracking, uptime monitoring, and status page service with a generous free tier.
  # gem "honeybadger"

  # Another exception tracking service.
  # gem "sentry-ruby"
  # gem "sentry-rails"
  # gem "sentry-sidekiq"

  # Use S3 for Active Storage by default.
  # gem "aws-sdk-s3", require: false
end

# Use Ruby hashes as readonly datasources for ActiveRecord-like models.
gem "active_hash"

# OPTIONAL BULLET TRAIN GEMS
# This section lists Ruby gems that we used to include by default. In an effort to
# reduce memory use we're not including these as hard dependencies anymore, but if
# you want to use them you can uncoment them.

# Microscope adds useful scopes targeting ActiveRecord `boolean`, `date` and `datetime` attributes.
# https://github.com/mirego/microscope
# gem "microscope"

# The bullet_train-action_models gem can use OpenAI during the CSV import process to
# automatically match column names to database attributes.
# https://github.com/alexrudall/ruby-openai
# gem "ruby-openai"

# awesome_print allows us to `ap` our objects for a clean presentation of them.
# https://github.com/awesome-print/awesome_print
# gem "awesome_print"

# xxhash was previously used by the `core` gems in the generation of random colors for user & team icons.
# If you have an existing app and need to preserve the random colors that were previously being generated
# you can do so by including xxhash here. For new apps, or if you don't care about preserving the colors,
# then there's no reason to include it.
# gem "xxhash"

# unicode-emoji is used by one method (strip_emojis) in the `core` repo that we don't seem to use anywhere.
# If you are using that method then you can uncomment this gem.
# gem "unicode-emoji"

# YOUR GEMS
# You can add any Ruby gems you need below. By keeping them separate from our gems above, you'll avoid the likelihood
# that you run into a merge conflict in the future.

# Email sending via SES (SendBulkEmail, suppression list, bounce/complaint via SNS).
gem "aws-sdk-sesv2", "~> 1.0"

# SNS client for confirming subscription handshakes from tenant SNS topics.
gem "aws-sdk-sns", "~> 1.0"

# ActionMailer adapter for SES v2 — used for SYSTEM mail (password reset,
# invitations, Devise notifications). Separate from the marketing send
# pipeline, which talks SES directly through Ses::ClientFor. Today we reuse
# Team #1's SES credentials for system mail (single-tenant alpha). When we
# open Lewsnetter to other tenants, system mail SHOULD move to a dedicated
# transactional provider (Postmark) so a tenant's SES misconfiguration can't
# break account flows.
gem "aws-actionmailer-ses", "~> 1.1"

# Per-list subscription state + one-click unsubscribe + List-Unsubscribe headers + SES suppression sync.
gem "mailkick"

# MJML → responsive HTML for email templates. Wraps the mjml CLI.
gem "mjml-rails"

# Markdown → HTML for the campaign body authoring path. The body markdown is
# rendered with SAFE options (no raw HTML) and substituted into the email
# template's `{{body}}` placeholder before MJML compilation.
gem "commonmarker", "~> 2.10" # 3.x changes rendering defaults; upgrade deliberately

# `premailer-rails` is already included in Bullet Train's bundle above —
# no need to duplicate here.

# LLM agent framework (already proven in IK Kit refactor).
gem "ruby_llm", "~> 2.2.0"

# Liquid templating for campaign body/subject/preheader variable substitution.
# Standard email-marketing syntax (Shopify, Mailchimp, Customer.io use it),
# so authors and AI agents both already speak it. Replaces the old custom
# {{key|fallback}} regex renderer.
gem "liquid", "~> 5.5"

# Audit/version history for the records that matter for "what did I send"
# auditability: Campaign, EmailTemplate, Segment. Stores per-save diffs in
# a `versions` table so we can answer "what was the body when this sent?
# who edited it? when?" after the fact. Whodunnit is wired through
# ApplicationController#user_for_paper_trail.
gem "paper_trail"

# MCP (Model Context Protocol) server. Mounted at /mcp via a Rack endpoint
# in routes.rb; auth handled by Mcp::DoorkeeperAuth middleware.
gem "fast-mcp", "~> 1.5", require: "fast_mcp"

# JSON Schema validation for MCP tool argument schemas.
gem "json-schema", "~> 5.1"

# Error tracking. The initializer at config/initializers/sentry.rb only
# activates when SENTRY_DSN is set, so dev + test runs never ship events.
gem "sentry-ruby"
gem "sentry-rails"

# 🚅 super scaffolding will insert new oauth providers above this line.

# Security floor (GHSA: protocol-relative redirect leaks the bearer token); omniauth-oauth2 alone lets it resolve older.
gem "oauth2", ">= 2.0.22"
