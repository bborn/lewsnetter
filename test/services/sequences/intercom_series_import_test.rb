require "test_helper"

# The Intercom Series port, end to end on a real exported series (two of
# "Connect Accts (Never Connected)"'s emails, trimmed to their content):
# blocks → markdown, the importer's sequence/step/segment wiring, and the
# rendered email with Intercom's merge tags resolved.
class Sequences::IntercomSeriesImportTest < ActiveSupport::TestCase
  EXPORT_DIR = Rails.root.join("test/fixtures/files/intercom_series")
  EMAIL_1 = "43856798" # button with {{custom_data.subdomain|fallback:"www"}}
  EMAIL_4 = "43879339" # URL-encoded tag inside an <a href>, plus an A/B variant

  setup do
    @team = create(:team)
    @sender = @team.sender_addresses.create!(
      email: "hello@example.com", name: "Hello", verified: true, ses_status: "verified"
    )
    @template = @team.email_templates.create!(name: "Ported",
      mjml_body: "<mjml><mj-body><mj-section><mj-column><mj-text>{{body}}</mj-text></mj-column></mj-section></mj-body></mjml>")
    @export = JSON.parse(EXPORT_DIR.join("381681.json").read)
  end

  test "blocks convert to markdown with merge tags intact" do
    md, warnings = Sequences::IntercomBlocks.to_markdown(blocks(EMAIL_1))
    assert_empty warnings
    assert_includes md, %(Hi {{first_name|fallback:"there"}}!)
    assert_includes md, %(**[Connect my accounts](https://{{custom_data.subdomain|fallback:"www"}}.example.com/tokens)**)
    assert_includes md, "Sam  \nCo-founder | Acme"

    md4, = Sequences::IntercomBlocks.to_markdown(blocks(EMAIL_4))
    assert_includes md4, %{(https://{{custom_data.subdomain | fallback:"www"}}.example.com/tokens)}
    assert_includes md4, "haven't connected", "HTML entities decode"
  end

  test "a paragraph starting with a number or # stays a paragraph" do
    md, = Sequences::IntercomBlocks.to_markdown([
      {"type" => "paragraph", "text" => "#1 tip"}, {"type" => "paragraph", "text" => "2. step"}
    ])
    assert_equal "\\#1 tip\n\n\\2. step", md
  end

  test "a conditional subject keeps its fallback line" do
    warnings = []
    subject = Sequences::IntercomBlocks.subject([{
      "type" => "ifElseStatement",
      "predicatesBlocksPairs" => [{"blocks" => [{"type" => "paragraph", "text" => "3 things in {{report_name}}"}]}],
      "fallbackBlocks" => [{"type" => "paragraph", "text" => "3 things you might&#x27;ve missed"}]
    }], warnings)

    assert_equal "3 things you might've missed", subject
    assert_equal ["conditional subject: kept the fallback (else) line"], warnings
  end

  test "real exported bodies render every link with the subscriber's subdomain, or the fallback" do
    [EMAIL_1, EMAIL_4].each do |ruleset|
      md, = Sequences::IntercomBlocks.to_markdown(blocks(ruleset))
      campaign = @team.campaigns.create!(email_template: @template, sender_address: @sender,
        subject: "x", body_markdown: md, status: "draft")

      with = @team.subscribers.create!(email: "a-#{ruleset}@example.com", name: "Sam Lee", subscribed: true,
        custom_attributes: {"subdomain" => "acme"})
      html = CampaignRenderer.new(campaign: campaign, subscriber: with).call.html
      assert_includes html, %(href="https://acme.example.com/tokens"), "ruleset #{ruleset}"
      assert_includes html, "Hi Sam!"
      assert_no_match(/\{\{|%7B%7B|fallback/, html, "no merge tag left unrendered (#{ruleset})")

      without = @team.subscribers.create!(email: "b-#{ruleset}@example.com", subscribed: true)
      html = CampaignRenderer.new(campaign: campaign, subscriber: without).call.html
      assert_includes html, %(href="https://www.example.com/tokens"), "ruleset #{ruleset}"
      assert_match(/Hi\s+there!/, html)
    end
  end

  test "imports a draft sequence with goal, step actions, finish wait and segments" do
    other = @team.sequences.create!(name: "Engagement", trigger_type: "event", trigger_event_name: "x")
    results = import(spec(exclude: ["Engagement", 999]))

    result = results.first
    assert_equal :created, result.status
    sequence = result.sequence
    assert sequence.draft?
    assert_equal "segment", sequence.trigger_type
    assert_equal "Never connected", sequence.trigger_segment.name
    assert_equal "Connected", sequence.exit_segment.name
    assert_equal "account:connected", sequence.goal_event_name
    assert_equal 3 * 1440, sequence.finish_after_minutes
    assert_equal "Didn't connect", sequence.completed_tag
    assert_equal [other.id], sequence.excluded_sequence_ids
    assert_equal @sender, sequence.sender_address

    first, second = sequence.steps
    assert_equal "[Action Needed] Connect Your Accounts💥", first.subject
    assert_equal 0, first.delay_minutes
    assert_equal ["goal", "Connected", true], [first.action_trigger, first.action_tag, first.action_exit]
    assert_equal @template, first.email_template
    assert_equal 8 * 1440 + 12 * 60, second.delay_minutes
    assert_equal "Connected", second.skip_segment.name
    assert_equal "Sent reminder", second.sent_tag
    assert_includes second.body_markdown, "connect your accounts"

    assert_includes result.warnings, "#{EMAIL_4}: A/B variant dropped (kept version A)"
    assert_includes result.warnings, "excluded series 999 isn't ported: rule dropped"
    assert_equal ["posts dropped"], result.changes

    assert_equal 2, @team.segments.where(name: ["Never connected", "Connected"]).count
    tagged = @team.subscribers.create!(email: "t@example.com", subscribed: true, tags: ["Connected"])
    assert sequence.subscriber_in_segment?(sequence.exit_segment, tagged)
  end

  test "re-running skips sequences that already exist" do
    import(spec)
    assert_no_difference -> { Sequence.count } do
      assert_equal :exists, import(spec).first.status
    end
  end

  test "a directory re-import links exclusions to sequences previously imported by export title" do
    with_series_directory do |dir, port|
      target = import(port, export_dir: dir, only: [101]).first.sequence

      existing, added = import(port, export_dir: dir)

      assert_equal [:exists, :created], [existing.status, added.status]
      assert_equal target.id, existing.sequence.id
      assert_equal [target.id], added.sequence.reload.excluded_sequence_ids, added.warnings.inspect
      assert_equal [target.name], added.excluded
      assert_empty added.warnings
    end
  end

  test "a filtered directory import resolves an exclusion outside the selection even in a dry run" do
    with_series_directory do |dir, port|
      target = import(port, export_dir: dir, only: [101]).first.sequence

      assert_no_difference("Sequence.count") do
        preview = import(port, export_dir: dir, only: [202], dry_run: true).first
        assert_equal :would_create, preview.status
        assert_equal [target.name], preview.excluded, preview.warnings.inspect
      end

      added = import(port, export_dir: dir, only: [202]).first
      assert_equal [target.id], added.sequence.reload.excluded_sequence_ids
      assert_empty added.warnings
    end
  end

  test "an unavailable export only prevents importing the series that needs it" do
    with_series_directory do |dir, port|
      File.unlink(File.join(dir, "101.json"))
      added = import(port, export_dir: dir, only: [202]).first
      assert_equal :created, added.status
      assert_empty added.excluded
      assert_includes added.warnings, "excluded series 101 isn't ported: rule dropped"
      assert_raises(Sequences::IntercomSeriesImporter::SpecError) { import(port, export_dir: dir) }
    end
  end

  test "filtered imports can skip a malformed reference export" do
    with_series_directory do |dir, port|
      ["{", "null", '{"series":[]}'].each do |contents|
        File.write(File.join(dir, "101.json"), contents)
        result = import(port, export_dir: dir, only: [202], dry_run: true).first
        assert_equal :would_create, result.status
        assert_includes result.warnings, "excluded series 101 isn't ported: rule dropped"
      end

      File.write(File.join(dir, "101.json"), "{")
      assert_raises(JSON::ParserError) { import(port, export_dir: dir, only: [101]) }
    end
  end

  test "a bad spec raises and creates nothing" do
    bad = spec
    bad["series"].first["steps"] << {"email" => "123"}
    assert_no_difference ["Sequence.count", "Segment.count"] do
      assert_raises(Sequences::IntercomSeriesImporter::SpecError) { import(bad) }
    end
  end

  test "a dry run through for_team reports the import and rolls it back" do
    importer = Sequences::IntercomSeriesImporter.for_team(@team, export_dir: EXPORT_DIR, spec: spec,
      sender_address_id: @sender.id, email_template_id: @template.id, dry_run: true)
    results = nil
    assert_no_difference ["Sequence.count", "SequenceStep.count", "Segment.count", "Campaign.count"] do
      results = importer.call
    end
    assert_equal [[:would_create, "Connect accounts", 2, nil]], results.map { [it.status, it.name, it.steps, it.sequence] }
    assert_equal ["Never connected", "Connected"], importer.created_segments
  end

  test "for_team looks ids up on the team and requires a template for a real run" do
    other = create(:team)
    other_template = other.email_templates.create!(name: "x", mjml_body: "<mjml/>")
    assert_raises(ActiveRecord::RecordNotFound) do
      Sequences::IntercomSeriesImporter.for_team(@team, export_dir: EXPORT_DIR, spec: spec,
        email_template_id: other_template.id)
    end
    assert_raises(Sequences::IntercomSeriesImporter::SpecError) do
      Sequences::IntercomSeriesImporter.for_team(@team, export_dir: EXPORT_DIR, spec: spec)
    end
  end

  test "only the segments an imported series uses are created" do
    with_unused = spec
    with_unused["segments"]["Unused"] = {"predicate" => "1 = 1"}
    import(with_unused)
    assert_nil @team.segments.find_by(name: "Unused")
  end

  private

  def blocks(ruleset)
    @export.dig("rulesets", ruleset, "ruleset_links", 0, "object", "localized_email_contents", 0, "blocks")
  end

  def with_series_directory
    Dir.mktmpdir do |dir|
      entries = {101 => "Welcome", 202 => "Follow up"}.map do |id, title|
        File.write(File.join(dir, "#{id}.json"), JSON.generate(series: {id: id, title: title}))
        {"intercom_id" => id, "trigger" => {"event" => "signed_up"}}
      end
      entries.last["exclude"] = [101]
      yield dir, {"series" => entries}
    end
  end

  def import(spec, export_dir: EXPORT_DIR, **options)
    Sequences::IntercomSeriesImporter.new(team: @team, export_dir: export_dir, spec: spec,
      sender_address: @sender, email_template: @template, **options).call
  end

  def spec(exclude: [])
    {
      "segments" => {
        "Never connected" => {"predicate" => "COALESCE(json_extract(subscribers.custom_attributes, '$.tokens_count'), 0) = 0"},
        "Connected" => {"rules" => {"type" => "group", "combinator" => "and", "rules" => [
          {"type" => "rule", "field" => "subscribers.tags", "operator" => "contains", "value" => "Connected"}
        ]}}
      },
      "series" => [{
        "intercom_id" => 381681,
        "name" => "Connect accounts",
        "trigger" => {"segment" => "Never connected"},
        "exclude" => exclude,
        "goal" => {"event" => "account:connected"},
        "exit_segment" => "Connected",
        "finish_after_days" => 3,
        "completed_tag" => "Didn't connect",
        "steps" => [
          {"email" => EMAIL_1, "action" => {"on" => "goal", "tag" => "Connected", "exit" => true}},
          {"email" => EMAIL_4, "wait_days" => 8, "wait_hours" => 12, "skip_segment" => "Connected",
           "sent_tag" => "Sent reminder"}
        ],
        "changes" => ["posts dropped"]
      }]
    }
  end
end
