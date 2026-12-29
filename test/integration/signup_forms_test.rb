require "test_helper"
require "support/signup_forms"

# What strangers can do with a sign-up form, and what they can't find out.
class SignupFormsTest < ActionDispatch::IntegrationTest
  include SignupForms

  # Every kind of address in docs/signup-forms.md.
  def addresses
    @team.subscribers.create!(email: "on@list.example", subscribed: true)
    @team.subscribers.create!(email: "left@list.example", subscribed: false, unsubscribed_at: 1.year.ago)
    @team.subscribers.create!(email: "spam@list.example", subscribed: false, complained_at: 1.year.ago)
    %w[complaint hard_bounce manual gdpr_request not_requested repeated_soft_bounce].each do |reason|
      @team.suppressions.create!(email: "#{reason}@list.example", reason: reason, suppressed_at: 1.month.ago)
    end
    waiting = @form.signups.create!(team: @team, email: "waiting@list.example", state: "waiting", confirmation_sent_at: 1.minute.ago)
    assert waiting.waiting?
    %w[new on left spam complaint hard_bounce manual gdpr_request not_requested repeated_soft_bounce waiting].map { "#{it}@list.example" } +
      ["new@nomail.example"]
  end

  def answer
    headers = response.headers.to_h.except("x-request-id", "x-runtime")
    [response.status, headers, response.body]
  end

  test "a stranger gets the same body, status and headers for every address" do
    answers = addresses.map do |email|
      sign_up email
      posted = answer
      follow_redirect!
      [email, posted, answer]
    end

    assert_equal 12, answers.size
    assert_equal 303, answers.first[1][0]
    assert_equal "/f/#{@form.slug}/sent", answers.first[1][1]["location"]
    assert_includes answers.first[2][2], "Check your email"
    answers.each do |email, posted, page|
      assert_equal answers.first[1], posted, email
      assert_equal answers.first[2], page, email
      assert_not_includes page[2], email
    end
  end

  test "the web request doesn't look an address up, whatever kind it is" do
    ActiveJob::Base.queue_adapter = :test
    questions = addresses.map do |email|
      get path, headers: {"REMOTE_ADDR" => "198.51.100.9"}
      stamp = css_select("input[name=stamp]").first["value"]
      travel 5.seconds
      Rails.cache.clear
      queries = []
      note = ->(*, payload) { queries << payload[:sql].gsub(/\d+/, "0") unless payload[:name] == "SCHEMA" }
      ActiveSupport::Notifications.subscribed(note, "sql.active_record") do
        post path, params: {stamp: stamp, email: email}, headers: {"REMOTE_ADDR" => "198.51.100.9"}
      end
      assert_response :see_other
      assert_empty queries.grep(/subscribers|suppressions/i)
      queries
    end
    assert_equal 1, questions.uniq.size
  ensure
    ActiveJob::Base.queue_adapter = :inline
  end

  test "the pages set no cookie and can't be framed, stored or scripted" do
    get path
    sign_up "a@list.example"
    [path, "#{path}/sent", "#{path}/welcome", "/f/nothing-here", "/confirm/#{last_signup.confirmation_token}", "/confirm/#{last_signup.confirmation_token}/stop", "/confirm/x"].each do |page|
      get page
      assert_nil response.headers["Set-Cookie"], page
      assert_equal "no-store", response.headers["Cache-Control"], page
      assert_includes response.headers["Content-Security-Policy"], "frame-ancestors 'none'"
      assert_includes response.headers["Content-Security-Policy"], "default-src 'none'"
      assert_no_match(/<script|style=/, response.body, page)
    end
  end

  test "somebody new: an email with a button, a page that asks, and only the button adds them" do
    sign_up "  New@List.example ", first_name: "Maya"
    signup = last_signup
    assert signup.waiting?
    assert_equal ["new@list.example"], @calls
    assert_empty @team.subscribers.with_email("new@list.example")

    link = html_of(@emails.sole)[%r{https?://[^"]+/confirm/[^"]+}]
    assert_equal signup.confirmation_url, link
    assert_includes text_of(@emails.sole), link

    2.times { get URI(link).path }
    assert_response :ok
    assert_includes response.body, "new@list.example"
    assert_empty @team.subscribers.with_email("new@list.example"), "opening the link must not add anybody"

    confirm signup
    assert_match %r{/f/#{@form.slug}/welcome\?go=}, response.location
    follow_redirect!
    assert_includes response.body, "You&#39;re in."
    subscriber = @team.subscribers.with_email("new@list.example").sole
    assert_equal ["Maya", true, ["from-form"]], [subscriber.name, subscriber.subscribed, subscriber.tags]
    signup.reload
    assert signup.confirmed?
    assert_equal subscriber, signup.subscriber
    assert_equal({"headline" => @form.headline, "button" => "Sign up", "consent" => @form.consent_line}, signup.wording)
  end

  test "somebody who is on the list gets the tags and the details they hadn't given, and nothing is replaced" do
    @form.update!(extra_fields: [{key: "city", label: "City"}, {key: "team", label: "Team"}])
    subscriber = @team.subscribers.create!(email: "on@list.example", subscribed: true, name: "Real Name", tags: ["vip"], custom_attributes: {"city" => "Duluth"})
    sign_up "on@list.example", first_name: "Fake", fields: {city: "Paris", team: "Blue", admin: "yes"}
    assert_equal ["on@list.example"], @calls
    assert_equal ["vip"], subscriber.reload.tags

    confirm last_signup
    subscriber.reload
    assert_equal "Real Name", subscriber.name
    assert_equal({"city" => "Duluth", "team" => "Blue"}, subscriber.custom_attributes)
    assert_equal ["vip", "from-form"], subscriber.tags
  end

  test "somebody who unsubscribed is back only when they press the button, on every row they have" do
    rows = 2.times.map { |n| @team.subscribers.create!(email: "left@list.example", external_id: "x#{n}", subscribed: false, unsubscribed_at: 1.year.ago) }
    @form.update_columns(confirmation_required: false)
    sign_up "left@list.example"
    assert_equal ["left@list.example"], @calls
    assert rows.none? { it.reload.subscribed }

    confirm last_signup
    assert rows.all? { it.reload.subscribed && it.unsubscribed_at.nil? }
  end

  test "somebody who marked an email as spam is never emailed or added, even with the suppression lifted" do
    @team.subscribers.create!(email: "spam@list.example", subscribed: false, complained_at: 1.year.ago)
    @team.suppressions.create!(email: "complaint@list.example", reason: "complaint", suppressed_at: 1.year.ago)
    %w[spam complaint].each do |name|
      sign_up "#{name}@list.example"
      assert_equal ["blocked", "complaint"], [last_signup.state, last_signup.block_reason]
    end
    assert_empty @calls
  end

  test "a hard bounce, the owner's block and an erasure request send nothing until the owner lifts them" do
    %w[hard_bounce manual gdpr_request not_requested].each do |reason|
      suppression = @team.suppressions.create!(email: "#{reason}@list.example", reason: reason, suppressed_at: 1.year.ago)
      sign_up suppression.email
      assert_equal ["blocked", reason], [last_signup.state, last_signup.block_reason]
      assert_empty @calls

      suppression.destroy!
      sign_up suppression.email
      assert_equal [suppression.email], @calls
      @calls.clear
    end
  end

  test "repeated soft bounces: one email, and the button lifts the suppression" do
    suppression = @team.suppressions.create!(email: "full@list.example", reason: "repeated_soft_bounce", suppressed_at: 1.month.ago)
    sign_up "full@list.example"
    first = last_signup
    travel 2.days
    sign_up "full@list.example"
    assert_equal "repeated_soft_bounce", last_signup.block_reason
    assert_equal 1, @calls.size

    confirm first
    assert_not Suppression.exists?(suppression.id)
    assert @team.subscribers.with_email("full@list.example").sole.subscribed
  end

  test "somebody suppressed between the email and the button isn't added" do
    sign_up "new@list.example"
    @team.suppressions.create!(email: "new@list.example", reason: "complaint", suppressed_at: Time.current)
    confirm last_signup
    assert_response :gone
    assert_includes response.body, "We couldn&#39;t add you"
    assert_empty @team.subscribers.with_email("new@list.example")
  end

  test "pressing twice, and an older email's button after leaving, change nothing" do
    sign_up "new@list.example"
    older = last_signup
    travel 11.minutes
    sign_up "new@list.example"
    newer = last_signup
    assert_equal 2, @calls.size

    travel 1.minute
    2.times { confirm newer }
    assert_response :see_other
    subscriber = @team.subscribers.with_email("new@list.example").sole
    subscriber.update!(subscribed: false, unsubscribed_at: Time.current)

    [newer, older].each do |signup|
      confirm signup
      assert_response :see_other
      get "/confirm/#{signup.confirmation_token}"
      assert_redirected_to "/f/#{@form.slug}/welcome"
    end
    assert_not subscriber.reload.subscribed
  end

  test "a link works for 7 days, then says so" do
    sign_up "new@list.example"
    token = last_signup.confirmation_token
    travel 7.days - 1.minute
    get "/confirm/#{token}"
    assert_response :ok
    travel 2.minutes
    get "/confirm/#{token}"
    assert_response :gone
    assert_includes response.body, "This link has expired"
    post "/confirm/#{token}"
    assert_response :gone
    assert_empty @team.subscribers.with_email("new@list.example")
  end

  test "a made-up or changed link is a plain 404" do
    sign_up "new@list.example"
    token = last_signup.confirmation_token
    ["x", token.sub(/.\z/) { (it == "0") ? "1" : "0" }, Rails.application.message_verifier(:signup_page).generate(last_signup.id)].each do |bad|
      get "/confirm/#{bad}"
      assert_response :not_found
      post "/confirm/#{bad}"
      assert_response :not_found
    end
  end

  test "the email has nothing the visitor typed" do
    @form.update!(extra_fields: [{key: "city", label: "City"}])
    sign_up "victim@list.example", first_name: "Zanzibarus", fields: {city: "Quetzalon"}, headers: {"HTTP_USER_AGENT" => "Xylophonic", "HTTP_REFERER" => "https://wickedness.example/x"}
    email = @emails.sole
    assert_equal({to_addresses: ["victim@list.example"]}, email[:destination].compact)
    everything = email.except(:destination).to_json
    %w[victim Zanzibarus Quetzalon Xylophonic wickedness].each { assert_not_includes everything, it }
    assert_equal "Please confirm your email", email.dig(:content, :simple, :subject, :data)
    assert_includes html_of(email), "Harbor Books · 1 Pier Road, Duluth, MN 55802"
    assert_no_match(%r{/track/|unsubscribe}i, html_of(email))
  end

  test "a name can't hold a link, and a long one is refused; what was typed stays" do
    ["see evil.example", "http://x", "www.x", "x" * 101].each do |name|
      sign_up "new@list.example", first_name: name
      assert_response :unprocessable_content
      assert_equal name, css_select("#first_name").first["value"]
      assert_equal "new@list.example", css_select("#email").first["value"]
    end
    assert_equal 0, Signup.count
    sign_up "new@list.example", first_name: "\u202EMary\u0000 Jo\u200B"
    assert_equal "Mary Jo", last_signup.first_name
  end

  QUESTIONS = [
    {key: "city", label: "City", required: true},
    {key: "story", label: "Your story", kind: "long_text"},
    {key: "size", label: "Size", kind: "choose_one", choices: ["S", "M, or so", "L"], required: true},
    {key: "topics", label: "Topics", kind: "choose_several", choices: ["Roses", "Herbs, fresh", "Trees"], required: true},
    {key: "colour", label: "Colour", kind: "choose_one", choices: %w[a b c d e f]},
    {key: "terms", label: "I agree to the terms", kind: "checkbox", required: true},
    {key: "calls", label: "You may call me", kind: "checkbox"}
  ].freeze
  ANSWERS = {city: "Duluth", story: "Line one\r\n\r\n\r\n\r\nLine two", size: "M, or so", topics: ["Trees", "Roses"], colour: "", terms: "1", calls: "0"}.freeze

  test "every kind of question is saved so that segments can use it" do
    @form.update!(extra_fields: QUESTIONS, first_name_required: true)
    sign_up "new@list.example", first_name: "Maya", fields: ANSWERS
    assert_response :see_other
    assert_equal QUESTIONS.pluck(:label), last_signup.wording["questions"]
    confirm last_signup
    subscriber = @team.subscribers.with_email("new@list.example").sole
    assert_equal({"city" => "Duluth", "story" => "Line one\n\nLine two", "size" => "M, or so", "topics" => ["Roses", "Trees"], "terms" => true, "calls" => false},
      subscriber.custom_attributes)

    [["topics", "array", "contains", "Roses", true], ["topics", "array", "contains", "Herbs, fresh", false], ["terms", "boolean", "equals", true, true],
      ["calls", "boolean", "equals", true, false], ["calls", "boolean", "equals", false, true], ["size", "string", "equals", "M, or so", true]].each do |key, type, operator, value, found|
      sql = Segments::PredicateCompiler.new({"type" => "group", "combinator" => "and", "rules" => [{"type" => "rule", "field" => "custom_attributes.#{key}", "value_type" => type, "operator" => operator, "value" => value}]}, team: @team).to_sql
      assert_equal found, @team.subscribers.where(sql).exists?(id: subscriber.id), "#{key} #{operator} #{value}"
    end
  end

  test "a required question must be answered, and a choice must be the form's own" do
    @form.update!(extra_fields: QUESTIONS, first_name_required: true)
    [
      ["first_name", {}, "Type your first name."],
      ["fields.city", {city: " "}, "Fill this in."],
      ["fields.city", {city: "see evil.example"}, "Leave out web addresses."],
      ["fields.story", {story: "a\nwww.evil.example"}, "Leave out web addresses."],
      ["fields.story", {story: "x" * 1001}, "Keep this under 1000 characters."],
      ["fields.size", {size: ""}, "Choose one."],
      ["fields.size", {size: "XXL"}, "Choose from the list."],
      ["fields.size", {size: ["S", "L"]}, "Choose one."],
      ["fields.topics", {topics: [""]}, "Choose at least one."],
      ["fields.topics", {topics: ["Roses", "Weeds"]}, "Choose from the list."],
      ["fields.topics", {topics: Array.new(500) { "t#{it}" }}, "Choose from the list."],
      ["fields.topics", {topics: {"a" => "Roses"}}, "Choose at least one."],
      ["fields.colour", {colour: "z"}, "Choose from the list."],
      ["fields.terms", {terms: "0"}, "Tick this box to sign up."],
      ["fields.terms", {terms: "maybe"}, "Tick this box to sign up."]
    ].each do |id, change, words|
      sign_up "new@list.example", first_name: ((id == "first_name") ? "" : "Maya"), fields: ANSWERS.merge(change)
      assert_response :unprocessable_content, "#{id} #{change}"
      assert_equal [words], css_select(".problem").map(&:text), "#{id} #{change}"
      assert css_select(".problem").first["id"] == "#{id}-problem"
    end
    assert_equal 0, Signup.count
  end

  test "a huge post costs little" do
    @form.update!(extra_fields: QUESTIONS)
    sign_up "new@list.example", first_name: "a" * 200_000, fields: ANSWERS.merge(story: "b\n" * 100_000, topics: Array.new(1000) { "x" * 200 })
    assert_response :unprocessable_content
    assert_operator response.body.size, :<, 40_000
    assert_equal ["", "Signup"], [Signup.tidy(nil), Signup.tidy("Signup")]
    assert_equal Signup::MOST_READ, Signup.tidy("a" * 9999).size
  end

  test "a mistake keeps every answer on the page" do
    @form.update!(extra_fields: QUESTIONS)
    sign_up "new@list.example", first_name: "www.x", fields: ANSWERS.merge(colour: "c")
    assert_response :unprocessable_content
    assert_equal "Line one\n\nLine two", css_select("textarea").first.text.strip
    assert_equal ["M, or so", "Roses", "Trees", "1"], css_select("input[checked]").pluck("value")
    assert_equal ["c"], css_select("option[selected]").pluck("value")
  end

  test "a question that wasn't sent, or left empty, changes nothing the team knows" do
    @form.update!(extra_fields: QUESTIONS.map { it.except(:required) })
    known = {"calls" => false, "topics" => ["Herbs, fresh"], "terms" => true}
    subscriber = @team.subscribers.create!(email: "on@list.example", subscribed: true, custom_attributes: known)
    sign_up "on@list.example", fields: {calls: "1", topics: ["Roses"], city: ""}
    assert_equal({"topics" => ["Roses"], "calls" => true}, last_signup.fields)
    confirm last_signup
    assert_equal known, subscriber.reload.custom_attributes
  end

  test "somebody who saw other questions sees the new ones first" do
    @form.update!(extra_fields: QUESTIONS.first(1))
    get path
    stamp = css_select("input[name=stamp]").first["value"]
    travel 5.seconds
    @form.update!(extra_fields: [QUESTIONS.first.except(:required)])
    post path, params: {email: "new@list.example", stamp: stamp}
    assert_response :unprocessable_content
    assert_includes response.body, "This form has just changed."
  end

  test "what isn't an address is refused" do
    ["", "x", "a@b", "a b@list.example", "a@list.example, b@list.example", "a@list.example\r\nBcc: b@list.example", "=1+1@list.example", "<x>@list.example", "é@list.example", "#{"a" * 65}@list.example"].each do |email|
      sign_up email
      assert_response :unprocessable_content, email
    end
    sign_up ["a@list.example"]
    assert_response :unprocessable_content
    assert_equal 0, Signup.count
    assert_empty @calls
  end

  test "extra answers that aren't a list of answers are ignored" do
    @form.update!(extra_fields: [{key: "city", label: "City"}])
    ["x", ["a"], ["a", "b"]].each do |fields|
      sign_up "new@list.example", fields: fields
      assert_response :see_other, fields.inspect
    end
    assert_equal [{}], Signup.distinct.pluck(:fields)
  end

  # ----- "I didn't ask for this" -----

  test "somebody who didn't ask can stop the team's email, with a button" do
    subscriber = @team.subscribers.create!(email: "victim@list.example", subscribed: true)
    sign_up "victim@list.example"
    signup = last_signup
    stop = "#{signup.confirmation_url}/stop"
    assert_includes html_of(@emails.sole), %(href="#{stop}")
    assert_includes text_of(@emails.sole), stop

    2.times { get URI(stop).path }
    assert_response :ok
    assert_includes response.body, "Somebody typed <b>victim@list.example</b> into a form of Harbor Books."
    assert_empty @team.suppressions, "opening the link must not change anything"

    2.times { post URI(stop).path }
    assert_response :ok
    assert_includes response.body, "Harbor Books can't send email to <b>victim@list.example</b> any more."
    assert_equal ["victim@list.example", "not_requested"], @team.suppressions.sole.then { [it.email, it.reason] }
    assert_not subscriber.reload.subscribed
    assert_equal ["blocked", "not_requested"], signup.reload.values_at(:state, :block_reason)
    get URI(stop).path
    assert_includes response.body, "You won't hear from them"

    confirm signup
    assert_response :gone
    travel 1.day
    sign_up "victim@list.example"
    assert_equal "not_requested", last_signup.block_reason
    assert_equal 1, @calls.size
  end

  test "it works after the link to confirm has expired, and after confirming" do
    sign_up "new@list.example"
    travel 8.days
    post "/confirm/#{last_signup.confirmation_token}/stop"
    assert_equal "new@list.example", @team.suppressions.sole.email

    sign_up "other@list.example"
    confirm last_signup
    post "/confirm/#{last_signup.confirmation_token}/stop"
    assert_equal 2, @team.suppressions.count
    assert_not @team.subscribers.with_email("other@list.example").sole.subscribed
    assert last_signup.confirmed?, "the record of the consent stays"
  end

  test "it also stops an address that was only suppressed for soft bounces, and leaves other reasons alone" do
    soft = @team.suppressions.create!(email: "full@list.example", reason: "repeated_soft_bounce", suppressed_at: 1.month.ago)
    sign_up "full@list.example"
    post "/confirm/#{last_signup.confirmation_token}/stop"
    assert_equal "not_requested", soft.reload.reason

    sign_up "spam@list.example"
    spam = @team.suppressions.create!(email: "spam@list.example", reason: "complaint", suppressed_at: Time.current)
    post "/confirm/#{last_signup.confirmation_token}/stop"
    assert_equal "complaint", spam.reload.reason
  end

  test "a made-up link stops nothing, and nor does another team's" do
    other = create(:team)
    sign_up "new@list.example"
    [:get, :post].each { |verb| public_send(verb, "/confirm/#{last_signup.confirmation_token}x/stop").then { assert_response :not_found } }
    assert_empty Suppression.all
    post "/confirm/#{last_signup.confirmation_token}/stop"
    assert_empty other.suppressions
  end

  # ----- Limits -----

  test "a visitor has 20 tries on a form in 10 minutes and 150 a day over all forms" do
    21.times { |n| sign_up "p#{n}@list.example", ip: "198.51.100.1" }
    assert_response :too_many_requests
    assert_includes response.body, "Too many tries"
    assert_equal 20, Signup.count
    sign_up "other@list.example", ip: "198.51.100.2"
    assert_response :see_other

    # 21 so far. A filled trap counts as a try too.
    other = signup_form(name: "Other")
    other.publish!
    129.times do |n|
      travel 11.minutes if (n % 20).zero?
      post path(n.even? ? @form : other), params: {notes_2: "x"}, headers: {"REMOTE_ADDR" => "198.51.100.1"}
      assert_response :see_other
    end
    travel 11.minutes
    sign_up "last@list.example", ip: "198.51.100.1"
    assert_response :too_many_requests
    travel 1.day
    sign_up "last@list.example", ip: "198.51.100.1"
    assert_response :see_other
  end

  test "one IPv6 home is one visitor, and nobody can name an address of their own" do
    20.times { |n| sign_up "p#{n}@list.example", ip: "2001:db8:1:2::#{n + 1}" }
    sign_up "p6@list.example", ip: "2001:db8:1:2:ffff::1"
    assert_response :too_many_requests

    20.times { |n| sign_up "r#{n}@list.example", ip: "198.51.100.7", headers: {"HTTP_CF_CONNECTING_IP" => "192.0.2.#{n}"} }
    sign_up "r6@list.example", ip: "198.51.100.7", headers: {"HTTP_CF_CONNECTING_IP" => "192.0.2.99"}
    assert_response :too_many_requests
  end

  test "an address gets 1 email in 10 minutes and 3 a day, however it is spelled, and the page never says so" do
    ["sam.lee@gmail.com", "samlee+1@gmail.com", "s.a.m.lee@googlemail.com"].each { sign_up it }
    assert_response :see_other
    assert_equal ["sam.lee@gmail.com"], @calls
    assert_equal "too_many_emails", last_signup.block_reason

    3.times do |n|
      travel 11.minutes
      sign_up "samlee+#{n}@gmail.com"
    end
    assert_equal 3, @calls.size
    travel 1.day
    sign_up "samlee@gmail.com"
    assert_equal 4, @calls.size
  end

  test "an address gets 10 emails a day from all teams together" do
    digest = Signup.mailbox_digest("sam@list.example")
    other = create(:team)
    form = other.signup_forms.create!(name: "X", headline: "X")
    10.times { |n| form.signups.create!(team: other, email: "sam+#{n}@list.example", state: "waiting", confirmation_sent_at: (n + 1).hours.ago) }
    assert_equal 10, Signup.where(mailbox_digest: digest).count
    sign_up "sam@list.example"
    assert_response :see_other
    assert_equal "too_many_emails", last_signup.block_reason
    assert_empty @calls
  end

  test "a full form asks people to come back, and tells the admins once a day" do
    @team.update!(signups_per_form_hour: 2)
    2.times { |n| sign_up "p#{n}@list.example" }
    assert_emails(1) { 2.times { |n| sign_up "late#{n}@list.example" } }
    assert_response :too_many_requests
    assert_includes response.body, "Please try again later"
    assert_equal 2, Signup.count
    mail = ActionMailer::Base.deliveries.last
    assert_equal [@user.email], mail.to
    assert_not_includes mail.to_s, "late0"

    travel 61.minutes
    sign_up "late@list.example"
    assert_response :see_other
    travel 1.day
    2.times { |n| sign_up "again#{n}@list.example" }
    assert_emails(1) { sign_up "again3@list.example" }
  end

  test "a team has a limit for a day over all its forms" do
    @team.update!(signups_per_day: 2)
    2.times { |n| sign_up "p#{n}@list.example" }
    other = signup_form(name: "Other")
    other.publish!
    travel 2.hours
    sign_up "p3@list.example", form: other
    assert_response :too_many_requests
    assert_equal [200, 1000], [Signup::PER_FORM_HOUR, Signup::PER_TEAM_DAY]
  end

  # ----- Bots -----

  test "a filled trap looks like success and saves nothing" do
    sign_up "bot@list.example", notes_2: "hi"
    assert_redirected_to "/f/#{@form.slug}/sent"
    assert_equal 0, Signup.count
  end

  test "without a stamp, with another form's, an old one, or too fast, nothing is saved" do
    other = signup_form(name: "Other")
    other.publish!
    get path(other)
    foreign = css_select("input[name=stamp]").first["value"]
    get path
    own = css_select("input[name=stamp]").first["value"]

    post path, params: {email: "bot@list.example", stamp: own}
    assert_response :unprocessable_content
    assert_includes response.body, "Please press the button once more."
    kept = css_select("input[name=stamp]").first["value"]
    travel 3.seconds
    post path, params: {email: "bot@list.example", stamp: foreign}
    assert_response :unprocessable_content
    post path, params: {email: "bot@list.example"}
    assert_response :unprocessable_content
    travel 2.days
    post path, params: {email: "bot@list.example", stamp: own}
    assert_response :unprocessable_content
    assert_equal 0, Signup.count

    travel_to 2.days.ago
    post path, params: {email: "person@list.example", stamp: kept}
    assert_response :see_other
  end

  test "somebody who read other words sees the new ones before we save their consent" do
    get path
    stamp = css_select("input[name=stamp]").first["value"]
    travel 5.seconds
    @form.update!(consent_line: "You'll get an email every day.")
    post path, params: {email: "new@list.example", stamp: stamp}
    assert_response :unprocessable_content
    assert_includes response.body, "This form has just changed."
    assert_includes response.body, "every day"
    assert_equal 0, Signup.count
  end

  test "a domain that can't receive mail gets nothing" do
    sign_up "new@nomail.example"
    assert_response :see_other
    assert_equal "no_mail", last_signup.block_reason
    assert_empty @calls
  end

  # ----- What is on the web -----

  test "the switch, a draft and a closed form" do
    draft = signup_form(name: "Draft")
    get path(draft)
    assert_response :not_found
    missing = response.body
    get "/f/no-such-form"
    assert_equal missing, response.body

    sign_up "new@list.example"
    @form.close!
    get path
    assert_response :not_found
    assert_includes response.body, "This form is closed"
    post path, params: {email: "b@list.example"}
    assert_response :not_found
    confirm last_signup
    assert_response :see_other, "who has an email can still confirm"

    @team.update!(signup_forms_enabled: false)
    ["", "/sent", "/welcome", "/style.css"].each do |page|
      get "#{path}#{page}"
      assert_response :not_found, page
    end
    get "/confirm/#{last_signup.confirmation_token}"
    assert_response :not_found
    assert_equal 1, Signup.count
  end

  test "the owner's words are text, never HTML" do
    bad = "<script>x</script><b>y</b>"
    @form.update!(headline: bad, intro: bad, consent_line: bad, button_label: "<i>go</i>", thanks_heading: bad, thanks_message: bad,
      confirmation_message: bad, confirmation_button: "<i>go</i>", extra_fields: [{key: "city", label: bad}])
    [path, "#{path}/sent", "#{path}/welcome"].each do |page|
      get page
      assert_response :ok
      assert_no_match(/<script>|<b>y|<i>go/, response.body)
    end
    sign_up "new@list.example"
    assert_no_match(/<script>x|<b>y|<i>go/, html_of(@emails.sole))
  end

  test "the public name is on the page that asks and in the email" do
    sign_up "a@list.example"
    get "/confirm/#{last_signup.confirmation_token}"
    assert_includes response.body, "to the list of Harbor Books?"
    assert_includes text_of(@emails.last), "you won't be added."

    @form.update!(public_name: "the <i>Sunday</i> notes")
    sign_up "b@list.example"
    get "/confirm/#{last_signup.confirmation_token}"
    assert_includes response.body, "to the &lt;i&gt;Sunday&lt;/i&gt; notes?"
    assert_includes html_of(@emails.last), "added to the &lt;i&gt;Sunday&lt;/i&gt; notes."
  end

  test "people are sent on only right after the button" do
    @form.update!(redirect_url: "https://shop.example/thanks?a=1&b=2")
    sign_up "new@list.example"
    confirm last_signup
    welcome = response.location
    assert_match %r{\A/f/}, welcome
    get welcome
    assert_equal "0;url=https://shop.example/thanks?a=1&b=2", css_select("meta[http-equiv=refresh]").first["content"]
    travel 11.minutes
    [welcome, "#{path}/welcome", "#{path}/welcome?go=1"].each do |page|
      get page
      assert_empty css_select("meta[http-equiv=refresh]")
      assert_equal "https://shop.example/thanks?a=1&b=2", css_select("main a").first["href"]
    end
  end

  test "a form without a confirmation email adds only addresses the team has never had" do
    @form.update_columns(confirmation_required: false)
    sign_up "new@list.example"
    assert_empty @calls
    assert_equal "added", last_signup.state
    assert @team.subscribers.with_email("new@list.example").sole.subscribed

    @team.subscribers.create!(email: "on@list.example", subscribed: true)
    sign_up "on@list.example", first_name: "Mallory"
    assert_equal ["on@list.example"], @calls
    assert_nil @team.subscribers.with_email("on@list.example").sole.name
  end

  test "what people type and their links stay out of the log" do
    log = StringIO.new
    logger = ActiveSupport::Logger.new(log)
    Rails.logger.broadcast_to(logger)
    ActiveJob::Base.logger.broadcast_to(logger) if ActiveJob::Base.logger != Rails.logger
    @form.update!(extra_fields: [{key: "city", label: "City"}])
    sign_up "private@list.example", first_name: "Zanzibarus", fields: {city: "Quetzalon"}
    token = last_signup.confirmation_token
    get "/confirm/#{token}"
    confirm last_signup
    lines = log.string.lines.grep_v(/\[1m|SELECT|INSERT|UPDATE/).join # SQL is only logged in development
    assert_includes lines, "/f/#{@form.slug}"
    ["private@", "Zanzibarus", "Quetzalon", token].each { assert_not_includes lines, it }
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end
end
