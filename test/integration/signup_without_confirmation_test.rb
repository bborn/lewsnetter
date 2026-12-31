require "test_helper"
require "support/signup_forms"
require "support/host_settings"
require "support/turnstile"

# A form whose owner turned the confirmation email off.
class SignupWithoutConfirmationTest < ActionDispatch::IntegrationTest
  include SignupForms
  include Turnstile

  teardown { ENV["BASE_URL"] = @original_base_url }
  setup do
    # Browser tests leave theirs behind.
    @original_base_url = ENV.delete("BASE_URL")
    @form.update_columns(confirmation_required: false)
    # Not a new team, which has a limit of its own.
    @team.update_columns(created_at: 1.year.ago)
    @campaign = email
    @campaign.deliveries.create!(subscriber: @a, status: "delivered", delivered_at: 1.day.ago)
  end

  def person(email) = @team.subscribers.with_email(email).first

  def email(**attributes)
    create(:campaign, team: @team, sender_address: @sender, body_markdown: nil, body_mjml: "<mjml><mj-body><mj-section><mj-column><mj-text>Hello. <a href=\"{{unsubscribe_url}}\">Unsubscribe</a></mj-text></mj-column></mj-section></mj-body></mjml>", **attributes)
  end

  # Follows the visitor to the page with the check, and returns its path.
  def go_to_check(email = "new@list.example", **typed)
    sign_up(email, **typed)
    follow_redirect!
    css_select("meta[http-equiv=refresh]").first["content"].delete_prefix("0;url=")
  end

  def mark = css_select(".cf-turnstile").first["data-cdata"]

  # What Cloudflare says about somebody it is sure of.
  def sure(**changes) = {success: true, action: "signup", cdata: mark, hostname: "www.example.com", **changes}

  test "without keys somebody new is on the list right away, and no email goes out" do
    sign_up "new@list.example", first_name: "Sam"
    assert_match %r{\A/f/#{@form.slug}/welcome\?go=}, response.location
    follow_redirect!
    assert_select "h1", "You're in."
    assert_select ".small", "If you unsubscribed before, check your email to confirm."
    assert_empty @calls
    assert last_signup.added?
    assert_nil last_signup.checked_at, "nothing was checked"
    assert_equal [true, "Sam", ["from-form"]], person("new@list.example").values_at(:subscribed, :name, :tags)
  end

  test "with keys the page checks first, and finishes when Cloudflare is sure" do
    turnstile { sure }
    check = go_to_check
    assert_empty @team.subscribers.with_email("new@list.example")
    get check
    policy = response.headers["content-security-policy"].split("; ").to_h { it.split(" ", 2) }
    nonce = css_select("script").map { it["nonce"] }.uniq.sole
    assert_equal ["'nonce-#{nonce}'", "https://challenges.cloudflare.com", "'self'", "'none'", "'none'"],
      policy.values_at("script-src", "frame-src", "form-action", "frame-ancestors", "default-src")
    assert_equal "own-site-key", css_select(".cf-turnstile").first["data-sitekey"]
    assert_not_includes response.body, "own-secret"
    ["new@list.example", "Harbor Books", @form.headline].each { assert_not_includes response.body, it }
    assert_nil response.headers["set-cookie"]

    post check, params: {"cf-turnstile-response" => "token"}
    assert_match %r{\A/f/#{@form.slug}/welcome\?go=}, response.location
    assert_equal [{"secret" => "own-secret", "response" => "token"}], @asked
    assert last_signup.added?
    assert last_signup.checked_at
    assert person("new@list.example").subscribed
    assert_empty @calls

    # A reload, or the button again.
    get check
    assert_match "/welcome", response.location
    post check, params: {email_me: "1"}
    assert_match "/welcome", response.location
    assert_empty @calls
  end

  test "any doubt shows a button, and the button sends the confirmation email" do
    reply = nil
    turnstile { reply }
    check = go_to_check
    get check
    other = @form.signups.create!(team: @team, email: "other@list.example")
    [
      {success: false, "error-codes": ["timeout-or-duplicate"]}, {}, [], "no json", sure(success: "true"),
      sure(cdata: Signups::BotCheck.new(other).mark), sure(cdata: nil), sure(action: "login"), sure(hostname: "evil.example")
    ].each do |doubt|
      reply = doubt
      post check, params: {"cf-turnstile-response" => "token"}
      assert_response :unprocessable_content, doubt.inspect
      assert_select "button", "Send me the email"
      assert_select "script", false
      assert last_signup.reload && Signup.find_by(email: "new@list.example").received?, doubt.inspect
    end
    # What nobody has to ask Cloudflare about.
    assert_no_difference -> { @asked.size } do
      [nil, "", "x" * 3000, ["a"], {"a" => "b"}].each do |junk|
        post check, params: {"cf-turnstile-response" => junk}
        assert_response :unprocessable_content
      end
    end
    assert_empty @calls

    post check, params: {email_me: "1"}
    assert_redirected_to "/f/#{@form.slug}/sent"
    follow_redirect!
    assert_includes response.body, "Check your email"
    assert_equal ["new@list.example"], @calls
    assert_empty @team.subscribers.with_email("new@list.example")
    # A pass that comes too late doesn't add them either.
    reply = {success: true, action: "signup", cdata: Signups::BotCheck.new(Signup.find_by(email: "new@list.example")).mark, hostname: "www.example.com"}
    post check, params: {"cf-turnstile-response" => "token"}
    assert_redirected_to "/f/#{@form.slug}/sent"
    assert_empty @team.subscribers.with_email("new@list.example")

    confirm Signup.find_by(email: "new@list.example")
    assert person("new@list.example").subscribed
  end

  test "when Cloudflare can't be reached the button is there too" do
    turnstile
    check = go_to_check
    post check, params: {"cf-turnstile-response" => "token"}
    assert_select "button", "Send me the email"
    assert last_signup.received?
  end

  test "somebody who closes the page gets the confirmation email" do
    turnstile { flunk }
    check = go_to_check
    SignupUpkeepJob.perform_now
    assert_empty @calls
    travel 11.minutes
    SignupUpkeepJob.perform_now
    assert_equal ["new@list.example"], @calls
    assert last_signup.waiting?
    get check
    assert_redirected_to "/f/#{@form.slug}/sent"
  end

  test "a form that closed meanwhile adds nobody, and says so" do
    turnstile { sure }
    check = go_to_check
    get check
    @form.close!
    post check, params: {"cf-turnstile-response" => "token"}
    assert_redirected_to path
    assert last_signup.received?
    assert_empty @team.subscribers.with_email("new@list.example")
  end

  test "a made-up link, a confirmation link and a team without forms have no check" do
    turnstile { sure }
    check = go_to_check
    signup = last_signup
    ["/check/x", "/check/#{signup.confirmation_token}", "/check/#{@form.id}"].each do |bad|
      get bad
      assert_response :not_found
      post bad, params: {email_me: "1"}
      assert_response :not_found
    end
    get "/confirm/#{check.split("/").last}"
    assert_response :not_found
    ["x\"><b>", "https://evil.example", ""].each do |bad|
      get "#{path}/check", params: {for: bad}
      assert_response :not_found
    end
    @team.update!(signup_forms_enabled: false)
    get check
    assert_response :not_found
    travel 2.hours
    @team.update!(signup_forms_enabled: true)
    get check
    assert_response :not_found
  end

  test "an address the team has had is left alone, and the visitor sees no difference" do
    @team.subscribers.create!(email: "on@list.example", subscribed: true, tags: ["vip"])
    @team.subscribers.create!(email: "bounced@list.example", subscribed: false, bounced_at: 1.year.ago)
    @team.subscribers.create!(email: "spam@list.example", subscribed: false, complained_at: 1.year.ago)
    %w[complaint hard_bounce manual gdpr_request not_requested repeated_soft_bounce].each do |reason|
      @team.suppressions.create!(email: "#{reason}@list.example", reason: reason, suppressed_at: 1.month.ago)
    end
    known = %w[on bounced spam complaint hard_bounce manual gdpr_request not_requested repeated_soft_bounce].map { "#{it}@list.example" }
    before = -> { [@team.subscribers.order(:id).map { it.attributes.except("updated_at") }, @team.suppressions.order(:id).map(&:attributes)] }
    was = before.call

    pages = ["new@list.example", *known].map do |email|
      sign_up email, first_name: "Mallory"
      first = [response.status, response.location.sub(/go=.*/, "")]
      follow_redirect!
      [first, response.status, response.body]
    end
    assert_equal 1, pages.uniq.size
    person("new@list.example").destroy!
    assert_equal was, before.call
    assert_empty @calls

    # Nor does the check for bots help, whatever it says.
    turnstile { sure }
    ["on@list.example", "bounced@list.example"].each do |email|
      check = go_to_check(email)
      get check
      post check, params: {"cf-turnstile-response" => "token"}
      assert_match "/welcome", response.location
      check = go_to_check(email)
      post check, params: {email_me: "1"}
      assert_match "/sent", response.location
      assert_equal ["blocked", "already_known"], last_signup.values_at(:state, :block_reason)
    end
    assert_equal was, before.call
    assert_empty @calls
  end

  test "somebody who unsubscribed gets the confirmation email, and sees the same page" do
    left = 2.times.map { |n| @team.subscribers.create!(email: "left@list.example", external_id: "x#{n}", subscribed: false, unsubscribed_at: 1.year.ago) }
    pages = %w[new@list.example left@list.example].map do |email|
      sign_up email, first_name: "Mallory"
      follow_redirect!
      response.body
    end
    assert_equal 1, pages.uniq.size
    assert_equal ["left@list.example"], @calls
    assert left.none? { it.reload.subscribed }

    confirm last_signup
    assert left.all? { it.reload.subscribed }
    follow_redirect!
    assert_not_includes response.body, "unsubscribed before"

    # One of their rows bounced or complained, or they're suppressed.
    left.first.update!(subscribed: false)
    [-> { left.last.update!(subscribed: false, bounced_at: Time.current) }, -> { left.last.update!(bounced_at: nil, complained_at: Time.current) },
      -> { left.last.update!(complained_at: nil) && @team.suppressions.create!(email: "left@list.example", reason: "repeated_soft_bounce", suppressed_at: 1.day.ago) }].each do |spoil|
      spoil.call
      travel 1.day
      assert_no_difference(-> { @calls.size }) { sign_up "left@list.example" }
      assert last_signup.blocked?
    end
  end

  test "where people pay for the app, nobody is added without the check" do
    form = @form
    SignupForm.find(form.id).confirm!(false)
    Signups::BotCheck.define_singleton_method(:billing_enabled?) { true }
    sign_up "new@list.example"
    assert_redirected_to "/f/#{form.slug}/sent"
    assert last_signup.waiting?

    # A page with the check that was opened before the keys went away.
    signup = form.signups.create!(team: @team, email: "two@list.example", checked_at: Time.current)
    SignupJob.perform_now(signup.id)
    assert signup.reload.waiting?
    assert_not form.confirmation_can_be_off?
    sign_in @user
    get edit_account_signup_form_url(form)
    assert_response :ok
    ["a script can add", "added right away", "Nobody checks", "After they sign up"].each { assert_no_match it, response.body }
    assert_select "p", /new people get it for now, because the check for bots isn't available/
    post preview_account_signup_form_url(form), params: {signup_form: {headline: "H"}}
    assert_not_includes response.parsed_body["done"]["html"], "unsubscribed before"
    sign_out @user
    assert_raises(ActiveRecord::RecordInvalid) { SignupForm.find(form.id).confirm!(false) }

    turnstile { sure }
    assert SignupForm.find(form.id).confirmation_can_be_off?
    sign_in @user
    get edit_account_signup_form_url(form)
    assert_select "p", /New people are added right away/
    assert_no_match "for now, because", response.body
    sign_out @user
    assert_match "/check", go_to_check("three@list.example")
  ensure
    Signups::BotCheck.singleton_class.remove_method(:billing_enabled?)
  end

  test "a new team adds 30 a day like this, and then people have to confirm" do
    [-> { @team.update_columns(created_at: 6.days.ago) }, -> { @team.update_columns(created_at: 1.year.ago) && Delivery.update_all(delivered_at: nil, status: "sent") }].each do |make_new|
      make_new.call
      assert @form.reload.adds_at_once?
      Signup.insert_all!(30.times.map { |n| {team_id: @team.id, signup_form_id: @form.id, email: "p#{n}@many.example", mailbox_digest: "m#{n}", state: "added", created_at: 1.hour.ago, updated_at: Time.current} })
      sign_up "late@list.example"
      assert_redirected_to "/f/#{@form.slug}/sent"
      assert last_signup.waiting?
      assert_equal ["late@list.example"], @calls.uniq
      Signup.delete_all
      @team.update_columns(created_at: 1.year.ago)
    end
  end

  test "a new team's forms share the 30 a day, and another team's don't count" do
    @team.update_columns(created_at: 1.day.ago)
    second = signup_form
    second.publish!
    second.update_columns(confirmation_required: false)
    add = ->(form, count, name) do
      count.times { |n| form.signups.create!(team: form.team, email: "#{name}#{n}@#{name}.example", state: "added") }
    end
    other = create(:team)
    add.call(other.signup_forms.create!(name: "F", headline: "F"), 40, "other")
    add.call(@form, 15, "first")
    add.call(second, 14, "second")

    sign_up "last@list.example", form: second
    assert last_signup.added?
    [@form, second].each_with_index do |form, n|
      sign_up "late#{n}@late.example", form: form
      assert_redirected_to "/f/#{form.slug}/sent"
      assert last_signup.waiting?
    end
    travel 25.hours
    sign_up "tomorrow@list.example"
    assert last_signup.added?
  end

  test "one mailbox, and many of one domain, are asked to confirm" do
    sign_up "sam@list.example"
    sign_up "sam+2@list.example"
    assert_equal ["sam+2@list.example"], @calls
    assert last_signup.waiting?

    19.times { |n| @form.signups.create!(team: @team, email: "p#{n}@list.example", state: "added") }
    sign_up "one-more@list.example"
    assert last_signup.waiting?
    sign_up "one-more@other.example"
    assert last_signup.added?
    travel 61.minutes
    sign_up "later@list.example"
    assert last_signup.added?

    other = create(:team)
    3.times { |n| other.signup_forms.create!(name: "F", headline: "F").signups.create!(team: other, email: "everywhere@list.example", state: "added") }
    sign_up "everywhere@list.example"
    assert last_signup.waiting?
  end

  test "with keys, one that hasn't passed the check is never added at once" do
    turnstile { sure }
    signup = @form.signups.create!(team: @team, email: "new@list.example")
    SignupJob.perform_now(signup.id)
    assert signup.reload.waiting?
    assert_equal ["new@list.example"], @calls
  end

  test "turning the confirmation on again counts for sign-ups that are on their way" do
    turnstile { sure }
    check = go_to_check
    get check
    @form.update_columns(confirmation_required: true)
    post check, params: {"cf-turnstile-response" => "token"}
    assert_redirected_to "/f/#{@form.slug}/sent"
    assert last_signup.waiting?
    assert_equal ["new@list.example"], @calls
  end

  test "the sequence starts, once, and a broken one keeps nobody off the list" do
    @team.update!(sequences_enabled: true)
    sequence = create(:sequence, team: @team, name: "Hello", trigger_type: "form", trigger_event_name: nil, status: "active", sender_address: @sender)
    create(:sequence_step, sequence: sequence, delay_minutes: 0)
    @form.update!(sequence: sequence)
    sign_up "new@list.example"
    assert_equal [person("new@list.example")], sequence.enrollments.map(&:subscriber)
    SignupJob.perform_now(last_signup.id)
    sign_up "new@list.example"
    assert_equal 1, sequence.enrollments.count

    sequence.update!(exit_segment: create(:segment, team: @team, definition: {"predicate" => "abs(-9223372036854775807 - 1) = 1"}))
    sign_up "two@list.example"
    assert person("two@list.example").subscribed
  end

  test "the first email says why it came, with a link to stop it, and only the first" do
    sign_up "new@list.example"
    subscriber = person("new@list.example")
    2.times { |n| SesSender.send_bulk(campaign: email(subject: "No #{n}"), subscribers: [subscriber, @b]) }
    first, _, second, = @emails
    assert_includes text_of(first), "your address was typed into a sign-up form"
    link = Nokogiri::HTML5(html_of(first)).css("a").find { it.text == "I didn't ask for this" }["href"]
    assert_match %r{\Ahttps://[^/]+/confirm/[^/]+/stop\z}, link, "not through the click counter"
    assert_includes first[:content][:simple][:headers].pluck(:name), "List-Unsubscribe"
    @emails.drop(1).each { assert_not_includes text_of(it), "typed into" }
    assert_equal "No 1", second.dig(:content, :simple, :subject, :data)

    signup = last_signup
    assert_equal Delivery.where(subscriber: subscriber).order(:id).first.ses_message_id, signup.ses_message_id

    get URI(link).path
    assert_select "button", "I didn't ask for this"
    post URI(link).path
    assert_not subscriber.reload.subscribed
    assert_equal "not_requested", @team.suppressions.find_by(email: "new@list.example").reason
    assert_equal ["added", "not_requested"], signup.reload.values_at(:state, :block_reason)
  end

  test "a plain email has it too, and a transactional one, but a failed send doesn't use it up" do
    sign_up "new@list.example"
    subscriber = person("new@list.example")
    ses { ses_refusal }
    SesSender.send_bulk(campaign: email, subscribers: [subscriber])
    assert_nil last_signup.confirmation_sent_at

    ses
    plain = email(body_mjml: nil, body_markdown: "Hello {{unsubscribe_url}}", plain_text_only: true)
    SesSender.send_bulk(campaign: plain, subscribers: [subscriber])
    assert_match %r{I didn't ask for this: https://\S+/stop\z}, text_of(@emails.last)
    assert last_signup.confirmation_sent_at
  end

  test "complaints about that email bring the confirmation back, tell the admins, and it stays" do
    rows = 2.times.map do |n|
      sign_up "p#{n}@list#{n}.example"
      SesSender.send_bulk(campaign: email, subscribers: [last_signup.subscriber])
      last_signup
    end
    rows.first.update!(complained_at: Time.current)
    @form.close_if_unwanted!
    assert_not @form.reload.confirmation_required

    rows.last.update!(complained_at: Time.current)
    log = StringIO.new
    logger = ActiveSupport::Logger.new(log)
    Rails.logger.broadcast_to(logger)
    assert_difference(-> { ActionMailer::Base.deliveries.size }, 1) { 2.times { SignupForm.find(@form.id).close_if_unwanted! } }
    Rails.logger.stop_broadcasting_to(logger)
    assert_equal 1, log.string.scan("[forms] team=#{@team.id} form=#{@form.id} reason=confirmation_on_for_complaints").size
    mail = ActionMailer::Base.deliveries.last
    assert_match "back on", mail.subject
    assert_includes mail.html_part.body.to_s, "marked your email as spam"
    assert_equal [true, "published"], @form.reload.values_at(:confirmation_required, :status), "it stays open"

    @form.close!
    travel 1.hour
    @form.publish!
    assert_not @form.confirmation_can_be_off?
    assert_raises(ActiveRecord::RecordInvalid) { SignupForm.find(@form.id).confirm!(false) }
    assert @form.reload.confirmation_required

    # 100 emails later they no longer count.
    Signup.insert_all!(100.times.map { |n| {team_id: @team.id, signup_form_id: @form.id, email: "q#{n}@list.example", mailbox_digest: n.to_s, state: "waiting", confirmation_sent_at: n.minutes.from_now, created_at: Time.current, updated_at: Time.current} })
    SignupForm.find(@form.id).confirm!(false)
    assert_not @form.reload.confirmation_required
  end
end

# With hosts of their own for customers.
class SignupCheckHostsTest < ActionDispatch::IntegrationTest
  include SignupForms
  include HostSettings
  include Turnstile

  setup do
    set("CUSTOMER_DOMAIN" => "links.example")
    @form.update_columns(confirmation_required: false)
  end

  test "the check is on the app's host only, and leads back to the team's" do
    turnstile { {success: true, action: "signup", cdata: Signups::BotCheck.new(last_signup).mark, hostname: "post.acme.example"} }
    host = URI(@form.url).host
    ask :get, path, host
    stamp = css_select("input[name=stamp]").first["value"]
    travel 5.seconds
    process :post, path, params: {stamp: stamp, email: "new@list.example"}, headers: {"Host" => host, "HTTPS" => "on"}
    ask :get, response.location, host
    assert_equal AllowedHosts::CUSTOMER_HOST_HEADERS["content-security-policy"], response.headers["content-security-policy"]
    address = Nokogiri::HTML5(response.body).at_css("meta[http-equiv=refresh]")["content"].delete_prefix("0;url=")
    assert_match %r{\Ahttps://post\.acme\.example/check/}, address

    check = URI(address).path
    %i[get post].each do |verb|
      ask verb, check, host
      assert_response :not_found
    end
    ask :get, check, "post.acme.example"
    assert_match "form-action 'self' https://#{host};", response.headers["content-security-policy"]
    process :post, check, params: {"cf-turnstile-response" => "token"}, headers: {"Host" => "post.acme.example", "HTTPS" => "on"}
    assert_match %r{\Ahttps://#{Regexp.escape(host)}/f/#{@form.slug}/welcome\?go=}, response.location
    assert last_signup.added?
  end
end
