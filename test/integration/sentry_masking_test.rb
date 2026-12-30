# frozen_string_literal: true

require "test_helper"
require "open3"

# Boots with Sentry on and a transport that keeps what it would send. Every
# request goes through the real middleware and both callbacks.
class SentryMaskingTest < ActiveSupport::TestCase
  SCRIPT = <<~'RUBY'
    signature = "ab12" * 10
    sign = ->(data) { "#{data}--#{signature}" }
    storage = "https://storage.example.com/acme-media/photo?X-Amz-Expires=300&X-Amz-Credential=made-up-key%2F2026&X-Amz-Signature=#{"cd34" * 16}&x-id=GetObject"
    links = {
      open: "/track/o/#{sign.("b3BlbmRhdGE=")}.gif",
      click: "/track/c/#{sign.("Y2xpY2tkYXRh/bW9yZWNsaWNr/bGFzdGNsaWNr+w==")}",
      encoded_click: "/track/c/#{sign.("Y2xpY2tkYXRh%2FbW9yZWNsaWNr%2Bw%3D%3D")}",
      unsubscribe: "/unsubscribe/#{sign.("dW5zdWJkYXRh")}",
      image: "/e/#{sign.("aW1hZ2VkYXRh")}",
      encoded_image: "/e/#{sign.("aW1hZ2VkYXRh%3D%3D").sub("--", "%2D%2D")}",
      disk: "/rails/active_storage/disk/#{sign.("ZGlza2RhdGE=")}/photo.png"
    }

    Sentry.configuration.traces_sample_rate = 1.0
    Sentry.configuration.background_worker_threads = 0
    sent = []
    transport = Sentry.get_current_client.transport
    transport.define_singleton_method(:send_event) { |event| sent << event.to_json_compatible }
    transport.define_singleton_method(:send_envelope) { |*| }

    # A request that fails after calling the storage service.
    ApplicationController.before_action do
      Sentry.add_breadcrumb(Sentry::Breadcrumb.new(category: "http", message: "GET #{storage}", data: {url: URI(storage), "X-Amz-Signature" => "cd34" * 16}))
      Sentry.with_child_span(op: "http.client", description: "GET #{storage}") do |span|
        span.set_data("url", storage)
        span.set_data("http.query", URI(storage).query)
      end
      raise "failed on #{request.params["next"] ? request.fullpath : request.path}"
    end
    ActiveStorage::DiskController.before_action { raise "failed on #{request.fullpath}" }

    ask = lambda do |env|
      sent.clear
      Rails.application.call(env)
    rescue RuntimeError
      nil
    end

    links.each do |name, path|
      env = Rack::MockRequest.env_for("https://post.acme.example#{path}?next=#{CGI.escape(links[:click])}", "HTTP_REFERER" => "https://post.acme.example#{path}", "HTTP_USER_AGENT" => "check")
      ask.call(env)
      puts "SENT #{{name: name, events: sent}.to_json}"
    end

    # What people type. Every value has "typed" in it.
    {
      "users/sign_in" => {method: "POST", params: {user: {email: "typed@acme.example", password: "typed-password"}}},
      "users/password/edit?reset_password_token=typed-token" => {},
      "users/password" => {method: "PUT", params: {user: {reset_password_token: "typed-token", password: "typed-password"}}},
      "users/password?locale=en" => {method: "POST", params: {user: {first_name: "typed name"}, campaign: {subject: "typed subject", body_markdown: "typed text"}}},
      "privacy?q=typed" => {},
      "webhooks/incoming/stripe_webhooks" => {method: "POST", "CONTENT_TYPE" => "application/json",
        :input => {id: "evt_1", type: "charge.refunded", data: {object: {billing_details: {name: "typed name"}}, previous_attributes: {name: "typed name"}}}.to_json}
    }.each do |path, options|
      ask.call(Rack::MockRequest.env_for("https://post.acme.example/#{path}", options.merge("HTTP_REFERER" => "https://post.acme.example/search?q=typed")))
      puts "FORM #{path.split("?").first} #{sent.to_json}"
    end

    # An invitation's code, in the job that mails it.
    UserMailer.define_method(:invited) { |_code| raise "no mail" }
    sent.clear
    begin
      ActionMailer::MailDeliveryJob.new("UserMailer", "invited", "deliver_now", args: ["typed-code"]).perform_now
    rescue RuntimeError
      nil
    end
    puts "JOB #{sent.to_json}"
  RUBY

  test "errors and sampled requests carry no signed address and nothing people type" do
    out, status = Open3.capture2e({"SENTRY_DSN" => "https://key@sentry.example/1", "RAILS_ENV" => "test", "STRIPE_WEBHOOKS_ENDPOINT_SECRET" => "whsec_made_up"},
      "bin/rails", "runner", SCRIPT, chdir: Rails.root.to_s)
    assert status.success?, out
    sent = out.scan(/^SENT (.*)$/).flatten.map { JSON.parse(it) }
    assert_equal 7, sent.size, out

    forms = out.scan(/^FORM (\S+) (.*)$/)
    assert_equal 6, forms.size, out
    forms.each do |path, json|
      refute_includes json, "typed"
      events = JSON.parse(json)
      assert_equal %w[event transaction], events.map { it["type"] }.sort, path
      events.each do |event|
        request = event.dig("contexts", "request")
        assert_equal %w[action controller url], request.keys.sort
        assert_equal "https://post.acme.example/search", event.dig("request", "headers", "Referer")
      end
    end
    assert_equal({"url" => "https://post.acme.example/users/sign_in", "controller" => "sessions", "action" => "create"},
      JSON.parse(forms.first.last).first.dig("contexts", "request"))

    job = out[/^JOB (.*)$/, 1]
    refute_includes job, "typed"
    error = JSON.parse(job).find { it["type"] == "event" }
    assert_equal ["ActionMailer::MailDeliveryJob", ["[FILTERED]", "[FILTERED]", "[FILTERED]", {"args" => ["[FILTERED]"]}]],
      error["extra"].values_at("active_job", "arguments")

    sent.each do |request|
      name, events = request.values_at("name", "events")
      error, transaction = events.partition { it["type"] == "event" }.map(&:first)
      assert error && transaction, "#{name}: #{events.map { it["type"] }}"

      text = events.to_json
      refute_match(/(ab12|cd34){3}|made-up-key/, text, name)
      # The data of each link, whole or in pieces.
      refute_match(/b3Blbm|Y2xpY2|bW9yZWN|bGFzdGN|dW5zdWJ|aW1hZ2|ZGlza2/, text, name)

      path = {"open" => "/track/o/[FILTERED].gif", "click" => "/track/c/[FILTERED]", "encoded_click" => "/track/c/[FILTERED]",
              "unsubscribe" => "/unsubscribe/[FILTERED]", "disk" => "/rails/active_storage/disk/[FILTERED]/photo.png"}
        .fetch(name, "/e/[FILTERED]")
      assert_equal "https://post.acme.example#{path}", error.dig("request", "url")
      assert_equal "https://post.acme.example#{path}", error.dig("request", "headers", "Referer")
      assert_includes error.dig("exception", "values", 0, "value"), "failed on #{path}?next="
      next if name == "disk"

      link = "GET https://storage.example.com/acme-media/photo?X-Amz-Expires=300&X-Amz-Credential=[FILTERED]&X-Amz-Signature=[FILTERED]&x-id=GetObject"
      span = transaction["spans"].find { it["op"] == "http.client" }
      assert_equal link, span["description"]
      assert_equal link.delete_prefix("GET "), span.dig("data", "url")
      assert_equal link.split("?").last, span.dig("data", "http.query")
      crumb = error.dig("breadcrumbs", "values").find { it["category"] == "http" }
      assert_equal link, crumb["message"]
      assert_equal link.delete_prefix("GET "), crumb.dig("data", "url")
      assert_equal "[FILTERED]", crumb.dig("data", "X-Amz-Signature")
    end
  end
end
