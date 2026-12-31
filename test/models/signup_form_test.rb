require "test_helper"
require "support/signup_forms"

class SignupFormTest < ActiveSupport::TestCase
  include SignupForms

  test "a slug comes from the name and is never used twice" do
    assert_match(/\Asunday-notes-[2-9b-z]{4}\z/, @form.slug)
    slugs = (1..20_000).map { SignupForm.slug_for("x", it) }
    assert_equal slugs.size, slugs.uniq.size
    assert_equal SignupForm::SLUG_NUMBERS, SignupForm::SLUG_NUMBERS.lcm(SignupForm::SLUG_STEP) / SignupForm::SLUG_STEP
    assert_not_equal SignupForm.slug_for("x", 1), SignupForm.slug_for("x", 1 + SignupForm::SLUG_NUMBERS)
    assert_match(/\Aform-/, SignupForm.slug_for("日本", 1))

    old = @form.slug
    @form.update!(name: "Other name")
    assert_equal old, @form.reload.slug
    @form.destroy!
    assert_not_equal old, signup_form.slug
  end

  test "it isn't published until Amazon and the sender are ready" do
    form = signup_form(name: "New")
    assert_empty form.publish_problems

    @team.ses_configuration.update!(sandbox: true)
    assert_match(/sandbox/, form.reload.publish_problems.sole)
    assert_raises(ActiveRecord::RecordInvalid) { form.publish! }
    @team.ses_configuration.update!(sandbox: false)

    @sender.update_columns(verified: false)
    assert_match(/isn't verified/, form.reload.publish_problems.sole)
    form.update!(sender_address: nil)
    assert_match(/No sender address/, form.publish_problems.sole)
    assert_raises(ActiveRecord::RecordInvalid) { @form.reload.update!(sender_address: nil) }
  end

  test "its sender is the team's own, and stays while the form is published" do
    form = signup_form(name: "New")
    form.sender_address = create(:sender_address, team: create(:team))
    assert_not form.valid?
    assert_not @sender.reload.destroy
    @form.close!
    assert @sender.reload.destroy
    assert_nil @form.reload.sender_address_id
  end

  test "a redirect is an https web page and nothing else" do
    ["https://shop.example/thanks?a=1&b=2", "", nil].each do |good|
      @form.redirect_url = good
      assert @form.valid?, good
    end
    ["http://shop.example", "javascript:alert(1)", "//shop.example", "https://", "https://shop", "https://user:pw@shop.example/", "https://shop.example/\"><b>",
      "https://shop.example/ x", "https://shop.example\nhttps://x.example", "https://shop.example\\@x.example", "data:text/html,x"].each do |bad|
      @form.redirect_url = bad
      assert_not @form.valid?, bad
    end
  end

  test "fields, tags and words that make no sense are refused" do
    {
      extra_fields: [Array.new(11) { {key: "k#{it}", label: "L"} }, [{key: "a", label: "A"}] * 2, [{key: "A b", label: "A"}], [{key: "a", label: ""}],
        [{key: "a"}], [{key: "a", label: "A", type: "file"}], "x", ["x"], {"a" => 1},
        [{key: "a", label: "A", kind: "file"}], [{key: "a", label: "x" * 201}], [{key: "a", label: "A", kind: "choose_one"}],
        [{key: "a", label: "A", kind: "choose_one", choices: ["One"]}], [{key: "a", label: "A", kind: "choose_several", choices: ["One", " One "]}],
        [{key: "a", label: "A", kind: "choose_one", choices: Array.new(21) { "c#{it}" }}], [{key: "a", label: "A", kind: "choose_one", choices: ["x" * 101, "y"]}]],
      tags: [Array.new(11) { "t#{it}" }, ["x" * 51]],
      headline: ["", "Hi {{first_name}}"], confirmation_message: ["{% if x %}"], button_label: ["x" * 41]
    }.each do |name, bads|
      bads.each do |bad|
        form = signup_form
        form[name] = bad
        assert_not form.valid?, "#{name}: #{bad.inspect}"
      end
    end
  end

  test "questions keep their order, and a row from before there were kinds is short text" do
    rows = [{"key" => "city", "label" => "City"}, {"key" => "size", "label" => "Size", "kind" => "choose_one", "required" => true, "choices" => %w[S M]}]
    @form.update!(extra_fields: rows)
    assert_equal rows, @form.reload.extra_fields
    city, size = @form.questions
    assert_equal ["short_text", false, []], [city.kind, city.required?, city.choices]
    assert_equal ["choose_one", true, %w[S M]], [size.kind, size.required?, size.choices]
    @form.update!(extra_fields: Array.new(10) { |n| {key: "k#{n}", label: "L", kind: "choose_several", choices: Array.new(20) { "c#{it}" }} })
  end

  test "more than 5 bounces in its last 100 emails close it and tell the admins, once" do
    rows = 100.times.map { |n| {team_id: @team.id, signup_form_id: @form.id, email: "p#{n}@list.example", mailbox_digest: n.to_s, state: "waiting", confirmation_sent_at: n.seconds.from_now, created_at: Time.current, updated_at: Time.current} }
    Signup.insert_all!(rows)
    old = @form.signups.create!(team: @team, email: "old@list.example", confirmation_sent_at: 1.day.ago, confirmation_bounced_at: 1.day.ago)
    @form.signups.where.not(id: old.id).limit(5).update_all(confirmation_bounced_at: Time.current)
    @form.close_if_unwanted!
    assert @form.reload.published?

    @form.signups.where(confirmation_bounced_at: nil).first.update!(confirmation_bounced_at: Time.current)
    assert_difference(-> { ActionMailer::Base.deliveries.size }, 1) { 2.times { SignupForm.find(@form.id).close_if_unwanted! } }
    assert_equal ["closed", "bounces"], @form.reload.values_at(:status, :closed_reason)

    travel 1.hour
    @form.publish!
    @form.close_if_unwanted!
    assert @form.reload.published?, "bounces from before it was published again don't count"
    assert_nil @form.closed_reason
  end

  test "2 spam reports in its last 100 emails close it and tell the admins, once" do
    make = ->(at, **more) { @form.signups.create!(team: @team, email: "p#{Signup.count}@list.example", state: "waiting", confirmation_sent_at: at, **more) }
    2.times { make.call(1.day.ago, complained_at: 1.day.ago) }
    make.call(1.minute.from_now, complained_at: Time.current)
    @form.close_if_unwanted!
    assert @form.reload.published?, "one report, and two from before it was published"

    # 100 later emails push the first report out.
    Signup.insert_all!(100.times.map { |n| {team_id: @team.id, signup_form_id: @form.id, email: "q#{n}@list.example", mailbox_digest: n.to_s, state: "waiting", confirmation_sent_at: (n + 2).minutes.from_now, created_at: Time.current, updated_at: Time.current} })
    make.call(3.hours.from_now, complained_at: Time.current)
    @form.close_if_unwanted!
    assert @form.reload.published?

    make.call(4.hours.from_now, complained_at: Time.current)
    assert_difference(-> { ActionMailer::Base.deliveries.size }, 1) { 2.times { SignupForm.find(@form.id).close_if_unwanted! } }
    assert_equal ["closed", "complaints"], @form.reload.values_at(:status, :closed_reason)
    assert_includes ActionMailer::Base.deliveries.last.html_part.body.to_s, "marked it as spam"
  end

  test "the confirmation email has no web address in its words" do
    %i[public_name confirmation_subject confirmation_message confirmation_button].each do |words|
      ["See evil.example", "https://evil.example", "www.x", "Go to EVIL.example/a"].each do |bad|
        @form.reload[words] = bad
        assert_not @form.valid?, "#{words}: #{bad}"
        assert @form.errors[words].any?
      end
    end
    @form.reload.update!(consent_line: "Read https://shop.example/privacy", intro: "From shop.example")
  end

  test "a web address around its words stops it from being published" do
    @team.create_brand_kit!(name: "Harbor")
    form = signup_form(name: "New")
    fine = {name: "St. Paul Books, Inc.", email: "first.last@example.com", reply_to: "jo.smith@example.com"}
    @sender.update_columns(fine)
    @team.update!(name: "Not shown.example")
    assert_empty form.reload.publish_problems, "the brand kit's name is the one in the email"

    {
      -> { @sender.update_columns(name: "Prize at evil.example") } => /sender's name .*\(evil\.example\)/,
      -> { @sender.update_columns(email: "www.evil@example.com") } => /sender's address/,
      -> { @sender.update_columns(reply_to: "www.evil@example.com") } => /reply-to/,
      -> { @team.brand_kit.update!(name: "https://evil.example/a now") } => %r{brand kit .*\(https://evil\.example/a\)},
      -> { @team.brand_kit.update!(name: nil) } => /team name .*shown\.example/,
      -> { @team.ses_configuration.update!(physical_postal_address: "1 Pier Road\nwww.evil.example") } => /postal address/
    }.each do |change, words|
      change.call
      form = SignupForm.find(form.id)
      assert_match words, form.publish_problems.sole
      assert_raises(ActiveRecord::RecordInvalid) { form.publish! }
      @sender.update_columns(fine)
      @team.brand_kit.update!(name: "Harbor")
    end
  end

  test "a team can have its own domain in its name, and no other" do
    form = signup_form(name: "New")
    ok = ->(name) do
      @team.update!(name: name)
      in_name = SignupForm.find(form.id).web_address_problems.empty?
      @team.update!(name: "Harbor Books")
      @sender.update!(name: name)
      assert_equal in_name, SignupForm.find(form.id).web_address_problems.empty?, name
      @sender.update!(name: "Harbor")
      in_name
    end

    @sender.update_columns(email: "someone@gmail.com", verified: true, ses_status: "success")
    assert_not ok.call("Gmail.com")
    domain = Team::SesDomain.create!(team: @team, domain: "something.com", status: "pending")
    assert_not ok.call("Something.com")
    domain.update!(status: "verified")
    ["Something.com", "The SOMETHING.COM shop", "Books (something.com)"].each { assert ok.call(it), it }
    ["something.com.evil.biz", "something.com/login", "www.something.com.evil.biz", "Something.com evil.biz", "https://something.com",
      "//something.com", "Something.com //", "evil-something.com", "something.com@evil.biz", "something.com,evil.biz", "a@something.com",
      "something.com:80", "something.com?u=evil.biz", "news.something.com"].each { assert_not ok.call(it), it }

    @team.ses_configuration.update!(unsubscribe_host: "news.something.com")
    assert ok.call("News.Something.com")
    LinkHost.where(host: "news.something.com").update_all(duplicate: true)
    assert_not ok.call("News.Something.com"), "another team's by now"
    Team::SesDomain.create!(team: create(:team), domain: "other.example", status: "verified")
    assert_not ok.call("Other.example")
  end

  test "one line in the log when a form closes itself or is full" do
    lines = []
    logger = ActiveSupport::Logger.new(StringIO.new)
    logger.define_singleton_method(:warn) { |text = nil, &block| lines << (text || block&.call) }
    original = Rails.logger
    Rails.logger = logger
    @team.update!(signups_per_form_hour: 1)
    @form.reload.signups.create!(team: @team, email: "a@list.example", state: "waiting", confirmation_sent_at: Time.current)
    3.times { @form.tell_admins_it_is_full }
    @team.update!(signups_per_form_hour: nil, signups_per_day: 1)
    2.times { @form.reload.tell_admins_it_is_full }
    2.times { @form.signups.create!(team: @team, email: "c@list.example", state: "waiting", confirmation_sent_at: Time.current, complained_at: Time.current) }
    2.times { SignupForm.find(@form.id).close_if_unwanted! }
    assert_equal %w[form_limit_an_hour team_limit_a_day closed_for_complaints].map { "[forms] team=#{@team.id} form=#{@form.id} reason=#{it}" }, lines.grep(/\[forms\]/)
  ensure
    Rails.logger = original if original
  end

  test "10 of its last 100 emails that weren't asked for tell the admins, once a day" do
    rows = 9.times.map { @form.signups.create!(team: @team, email: "p#{it}@list.example", state: "waiting", confirmation_sent_at: Time.current) }
    # Turned away without an email, so it doesn't count.
    @form.signups.create!(team: @team, email: "again@list.example").block!("not_requested")
    assert_no_difference(-> { ActionMailer::Base.deliveries.size }) { rows.each { Signups::Refusal.new(it).call } }

    more = 2.times.map { @form.signups.create!(team: @team, email: "m#{it}@list.example", state: "waiting", confirmation_sent_at: Time.current) }
    assert_difference(-> { ActionMailer::Base.deliveries.size }, 1) { more.each { Signups::Refusal.new(Signup.find(it.id)).call } }
    mail = ActionMailer::Base.deliveries.last
    [mail.html_part, mail.text_part].each { assert_includes it.body.to_s, "still open" }
    assert @form.reload.published?

    travel 25.hours
    row = @form.signups.create!(team: @team, email: "next@list.example", state: "waiting", confirmation_sent_at: Time.current)
    assert_difference(-> { ActionMailer::Base.deliveries.size }, 1) { Signups::Refusal.new(row).call }
  end

  test "deleting a form, a subscriber or a team leaves no sign-up behind" do
    make = ->(email) { @form.signups.create!(team: @team, email: email) }
    subscriber = @team.subscribers.create!(email: "x@list.example")
    make.call("x@list.example")
    make.call("x@list.example").update!(subscriber: subscriber, state: "confirmed")
    other = make.call("y@list.example")
    subscriber.destroy!
    assert_equal [other], Signup.all.to_a

    @form.destroy!
    assert_equal 0, Signup.count
    form = signup_form
    form.signups.create!(team: @team, email: "z@list.example")
    form.update_columns(status: "published")
    @team.destroy!
    assert_equal [0, 0], [Signup.count, SignupForm.count]
  end

  test "the address of a sign-up is encrypted" do
    @form.signups.create!(team: @team, email: "Secret@list.example")
    raw = Signup.connection.select_value("SELECT email FROM signups")
    assert_not_includes raw, "secret@"
    assert Signup.exists?(email: "secret@list.example")
  end
end
