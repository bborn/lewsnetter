# frozen_string_literal: true

require "test_helper"

class SentryMaskingUnitTest < ActiveSupport::TestCase
  TOKEN = "ZGF0YQ==--#{"ab12" * 16}".freeze

  setup do
    configuration = Sentry::Configuration.new
    @event = Sentry::ErrorEvent.new(configuration: configuration, message: "failed on /e/#{TOKEN}")
    @event.rack_env = Rack::MockRequest.env_for("/e/#{TOKEN}")
    @event.request.query_string = "id=#{TOKEN}"
    @event.transaction = "/e/#{TOKEN}"
    @event.tags = {page: "/e/#{TOKEN}", team: 5}
    @event.contexts = {"request" => {url: "https://a.example/x?code=ab12", params: {"user" => {"password" => "ab12"}, "page" => "2"}}}
    @event.breadcrumbs = Sentry::BreadcrumbBuffer.new(5)
    @event.breadcrumbs.record(Sentry::Breadcrumb.new(category: "http", message: "GET /e/#{TOKEN}", data: {path: "/e/#{TOKEN}", status: 302}))
  end

  test "every part of an event is masked and the rest stays" do
    original = @event.breadcrumbs
    sent = SentryMasking.mask(@event).to_json_compatible

    refute_includes sent.to_json, "ab12"
    assert_equal "/e/[FILTERED]", sent["transaction"]
    assert_equal "id=[FILTERED]", sent["request"]["query_string"]
    assert_equal({"page" => "/e/[FILTERED]", "team" => 5}, sent["tags"])
    assert_equal({"path" => "/e/[FILTERED]", "status" => 302}, sent["breadcrumbs"]["values"][0]["data"])
    assert_equal({"url" => "https://a.example/x", "params" => {"user" => {"password" => "[FILTERED]"}, "page" => "2"}}, sent["contexts"]["request"])
    # A request that is still running keeps its own.
    assert_includes original.peek.message, TOKEN
  end

  test "a part that can't be masked is left out and the event still goes" do
    broken = ->(*) { raise "no" }
    {
      @event.request => %i[url= query_string= headers=], @event => %i[transaction= message= tags= contexts= breadcrumbs=]
    }.each { |object, setters| setters.each { object.define_singleton_method(it, &broken) } }

    sent = SentryMasking.mask(@event).to_json_compatible
    refute_includes sent.to_json, "ab12"
    assert_equal @event.event_id, sent["event_id"]
    assert_equal "GET", sent["request"]["method"]
    assert_nil sent["breadcrumbs"]
  end

  test "spans that can't be masked become an empty list" do
    event = Sentry::TransactionEvent.allocate
    event.spans = [{description: TOKEN}]
    event.define_singleton_method(:spans=) { |_| raise "no" }
    assert_equal [], SentryMasking.mask(event).spans
  end

  test "form fields, queries of our addresses and values in SQL are left out" do
    typed = "typed 'text''s"
    sql = "SELECT * FROM subscribers WHERE team_id = 5 AND email IN ('typed@a.example', 'it''s typed')"
    @event.breadcrumbs.record(Sentry::Breadcrumb.new(category: "process_action.action_controller", data: {action: "create", params: {name: typed}, path: "/x?q=typed"}))
    @event.breadcrumbs.record(Sentry::Breadcrumb.new(category: "sql.active_record", data: {sql: sql}))
    @event.contexts["action_cable"] = {params: {id: 1}, data: {"content" => typed}}
    @event.request.headers = {"Referer" => "https://a.example/x?q=typed", "Accept" => "*/*"}
    sent = SentryMasking.mask(@event).to_json_compatible
    refute_includes sent.to_json, "typed"
    assert_equal({"Referer" => "https://a.example/x", "Accept" => "*/*"}, sent["request"]["headers"])
    crumbs = sent["breadcrumbs"]["values"].last(2).map { it["data"] }
    assert_equal({"action" => "create", "path" => "/x"}, crumbs[0])
    assert_equal "SELECT * FROM subscribers WHERE team_id = 5 AND email IN (?, ?)", crumbs[1]["sql"]

    transaction = Sentry::TransactionEvent.allocate
    transaction.spans = [{op: "db.sql.active_record", description: sql, data: {}}, {op: "view.process_action.action_controller", description: "A#b", data: {params: {name: typed}, path: "/x?q=typed", method: "GET"}}]
    spans = SentryMasking.mask(transaction).spans
    refute_includes spans.to_json, "typed"
    assert_equal({path: "/x", method: "GET"}, spans[1][:data])
  end

  test "a failed job's arguments keep numbers and records, and no text" do
    gid = "gid://acme/Team::SesConfiguration/7"
    deep = 20.times.inject("typed") { |inner, _| [inner] }
    @event.extra = {
      active_job: "ActionMailer::MailDeliveryJob",
      arguments: ["typed", :typed, 5, 1.5, true, false, nil, gid, {:args => ["typed", {team: gid, note: "typed"}], "typed@acme.example" => 3},
        "#{gid}?note=typed", "typed #{gid}", "#{gid}\ntyped", "gid://acme/Team/typed", Struct.new(:to_s).new("typed"), deep]
    }
    extra = SentryMasking.mask(@event).to_json_compatible["extra"]

    refute_includes extra.to_json, "typed"
    assert_equal "ActionMailer::MailDeliveryJob", extra["active_job"]
    masked = "[FILTERED]"
    assert_equal [masked, masked, 5, 1.5, true, false, nil, gid, {"args" => [masked, {"team" => gid, "note" => masked}], masked => 3}, *[masked] * 5],
      extra["arguments"][0..-2]
  end

  test "odd values never get through raw" do
    unreadable = Object.new.tap { |object| def object.to_s = raise("no") }
    loops = []
    loops << loops << "/e/#{TOKEN}"
    cleaned = SentryMasking.clean({:a => unreadable, :b => URI("https://a.example/e/#{TOKEN}"), :c => "\xFF /e/#{TOKEN}", :"/e/#{TOKEN}" => 1, "X-Amz-Credential" => "key", :d => loops, :e => :plain, :f => nil})
    refute_includes cleaned.inspect, "ab12"
    assert_equal "[FILTERED]", cleaned[:a]
    assert_equal "https://a.example/e/[FILTERED]", cleaned[:b]
    assert_equal "[FILTERED]", cleaned["X-Amz-Credential"]
    assert_equal :plain, cleaned[:e]
  end

  test "a storage link inside another address is masked too" do
    link = CGI.escape("https://storage.example.com/a?X-Amz-Credential=made-up&X-Amz-Signature=#{"ab12" * 16}&x-id=Get")
    masked = SentryMasking.clean("/go?to=#{link}&page=2")
    refute_match(/made-up|ab12/, masked)
    assert masked.end_with?("%26x-id%3DGet&page=2"), masked
  end

  test "ordinary text is left alone" do
    ["/account/campaigns/2--draft", "Couldn't find Campaign", "a" * 64, "/track/c/plain/path", "commit 6c53a4c--x"].each do |text|
      assert_equal text, SentryMasking.clean(text)
    end
  end
end
