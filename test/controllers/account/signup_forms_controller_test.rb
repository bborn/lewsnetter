require "test_helper"
require "support/signup_forms"

class Account::SignupFormsControllerTest < ActionDispatch::IntegrationTest
  include SignupForms

  setup { sign_in @user }

  def save(form = @form, press: "save", after: "message", **settings)
    patch account_signup_form_url(form), params: {signup_form: {name: form.name, **settings}, after: after, then: press}
  end

  test "every page is a 404 while the switch is off, and the menu doesn't have it" do
    get account_team_signup_forms_url(@team)
    assert_select "nav a[href=?], a[href=?]", *[account_team_signup_forms_path(@team)] * 2
    @team.update!(signup_forms_enabled: false)
    get account_team_suppressions_url(@team)
    assert_select "a[href=?]", account_team_signup_forms_path(@team), count: 0

    requests = [[:get, account_team_signup_forms_url(@team)], [:get, new_account_team_signup_form_url(@team)], [:get, edit_account_signup_form_url(@form)],
      [:patch, account_signup_form_url(@form)], [:post, preview_account_signup_form_url(@form)], [:delete, account_signup_form_url(@form)]]
    requests.each do |verb, url|
      sign_in @user
      public_send(verb, url, params: {signup_form: {name: "x"}})
      assert_response :not_found, url
    end
  end

  test "a new team has them, and is told what to do before it can publish" do
    team = create(:team, name: "Brand New")
    assert team.signup_forms_enabled
    create(:membership, user: @user, team: team, role_ids: ["admin"])
    get account_team_signup_forms_url(team)
    assert_select "a", "New form"
    post account_team_signup_forms_url(team), params: {signup_form: {name: "First", headline: "Hello"}}
    form = team.signup_forms.sole
    in_production { follow_redirect! }
    assert_response :ok
    checklist = css_select("[data-signup-form-target=checklist]").first
    assert_match(/Fix before publishing\s+0 of 2/, checklist.text)
    assert_equal [account_team_email_sending_path(team), account_team_sender_addresses_path(team)], checklist.css("a").pluck("href")
    checklist.css("a").each do |link|
      get link["href"]
      assert_response :ok, link["href"]
    end

    %w[publish test].each do |press|
      in_production { save(form, press: press) }
      assert_redirected_to edit_account_signup_form_url(form)
      assert_match(/\ASaved, but .*sending isn't set up/, flash[:alert])
    end
    assert form.reload.draft?
    get path(form)
    assert_response :not_found
  end

  test "the list counts people, not tries" do
    make = ->(email, state, form = @form) { form.signups.create!(team: @team, email: email, state: state, block_reason: ("no_mail" if state == "blocked")) }
    make.call("a@list.example", "waiting")
    2.times { make.call("a@list.example", "confirmed") }
    make.call("b@list.example", "added")
    2.times { make.call("c@list.example", "waiting") }
    make.call("d@list.example", "blocked")
    other = signup_form(name: "Second")
    make.call("a@list.example", "waiting", other)
    get account_team_signup_forms_url(@team)
    rows = css_select("tbody tr").to_h { |row| [row.at_css("a").text, row.css("td")[2..4].map { it.text.squish }] }
    assert_equal({"Sunday notes" => ["0", "3", "2 67%"], "Second" => ["–", "–", "–"]}, rows)
  end

  test "another team's form is a 404, and a plain member can't open the pages" do
    other = create(:team, signup_forms_enabled: true).signup_forms.create!(name: "X", headline: "X")
    [[:get, edit_account_signup_form_url(other)], [:patch, account_signup_form_url(other)], [:post, preview_account_signup_form_url(other)], [:delete, account_signup_form_url(other)]].each do |verb, url|
      sign_in @user
      public_send(verb, url, params: {signup_form: {name: "Taken"}})
      assert_response :not_found
    end
    assert_equal "X", other.reload.name

    member = create(:onboarded_user)
    create(:membership, user: member, team: @team)
    sign_in member
    [[:get, account_team_signup_forms_url(@team)], [:get, edit_account_signup_form_url(@form)], [:patch, account_signup_form_url(@form)]].each do |verb, url|
      public_send(verb, url, params: {signup_form: {name: "Taken"}})
      assert_response :redirect, url
      assert_no_match(/signup_forms/, response.location)
    end
    assert_equal "Sunday notes", @form.reload.name
  end

  test "another team's sender address isn't shown or used" do
    theirs = create(:team).sender_addresses.create!(email: "hidden@other.example", name: "Other", verified: true)
    post preview_account_signup_form_url(@form), params: {signup_form: {sender_address_id: theirs.id}}
    assert_response :not_found
    sign_in @user
    save sender_address_id: theirs.id
    assert_response :not_found
    assert_equal @sender, @form.reload.sender_address
  end

  test "the list" do
    signup_form(name: "Footer form")
    @form.signups.create!(team: @team, email: "private@list.example", created_at: 2.hours.ago)
    signup_form(name: "Old").update_columns(status: "closed", closed_reason: "complaints")
    get account_team_signup_forms_url(@team)
    assert_response :ok
    assert_select "tbody tr", 3
    assert_select "tr", text: /Sunday notes.*Published.*about 2 hours ago/m
    assert_select "tr", text: /Footer form.*Draft.*–/m
    assert_select "tr", text: /Old.*Closed.*Reported as spam/m
    assert_no_match(/private@/, response.body)

    SignupForm.destroy_all
    get account_team_signup_forms_url(@team)
    assert_includes response.body, "No forms yet"
  end

  test "a new form starts as a draft with a verified sender" do
    post account_team_signup_forms_url(@team), params: {signup_form: {name: "Guides", headline: "Free guides", status: "published", confirmation_required: "0"}}
    form = @team.signup_forms.order(:id).last
    assert_redirected_to edit_account_signup_form_url(form)
    assert_equal ["draft", true, @sender], [form.status, form.confirmation_required, form.sender_address]
    follow_redirect!
    assert_response :ok
    assert_select ".badge", text: "Draft"

    post account_team_signup_forms_url(@team), params: {signup_form: {name: "Guides", headline: ""}}
    assert_response :unprocessable_content
    assert_select "[role=alert]", text: /Headline can't be blank/
  end

  test "a person turns the confirmation off and on, unless too many emails came back" do
    get edit_account_signup_form_url(@form)
    assert_select "button[value=confirmation_off][data-turbo-confirm*='sign up somebody else']"
    patch account_signup_form_url(@form), params: {signup_form: {headline: "New words"}, then: "confirmation_off"}
    assert_equal ["New words", false], @form.reload.values_at(:headline, :confirmation_required)
    follow_redirect!
    assert_select ".badge", text: "Off"
    assert_select "h2", "After they sign up"
    patch account_signup_form_url(@form), params: {signup_form: {headline: "New words"}, then: "confirmation_on"}
    assert @form.reload.confirmation_required

    2.times { @form.signups.create!(team: @team, email: "p#{it}@list.example", state: "added", confirmation_sent_at: Time.current, complained_at: Time.current) }
    get edit_account_signup_form_url(@form)
    assert_select "button[value=confirmation_off]", false
    assert_includes response.body, "be turned off for now: too many"
    patch account_signup_form_url(@form), params: {signup_form: {headline: "New words"}, then: "confirmation_off"}
    assert @form.reload.confirmation_required
    assert_match "be turned off for now: too many", flash[:alert]
  end

  test "without a bot check the warnings say so, and it can still be turned off" do
    warning = "No bot check is set up on this install, so a script can add hundreds of addresses to your list. Set TURNSTILE_SITE_KEY and TURNSTILE_SECRET_KEY first."
    pages = -> do
      @form.update_columns(confirmation_required: true)
      get edit_account_signup_form_url(@form)
      asked = css_select("button[value=confirmation_off]").sole
      assert_equal "Turn it off", asked["data-confirm-label"]
      patch account_signup_form_url(@form), params: {signup_form: {headline: "H"}, then: "confirmation_off"}
      assert_not @form.reload.confirmation_required
      follow_redirect!
      [asked["data-turbo-confirm"], css_select("#signup_form").text.squish]
    end
    pages.call.each { assert_includes it, warning }
    ENV.update("TURNSTILE_SITE_KEY" => "site", "TURNSTILE_SECRET_KEY" => "secret")
    pages.call.each { assert_not_includes it, "bot check" }
  ensure
    %w[TURNSTILE_SITE_KEY TURNSTILE_SECRET_KEY].each { ENV.delete(it) }
  end

  test "saving keeps everything on the page, and never touches the confirmation" do
    save public_name: "the Sunday notes", headline: "H", intro: "I", ask_first_name: "0", button_label: "B", consent_line: "C",
      confirmation_subject: "S", confirmation_message: "M", confirmation_button: "Yes", thanks_heading: "T", thanks_message: "TM",
      sender_address_id: @sender.id, tags: ["one", "two", "one", ""], extra_fields: {"7" => {key: "", label: "Which city?"}, "1" => {key: "", label: "Which city?"}, "5" => {key: "", label: "2 pets"}},
      confirmation_required: "0", status: "closed", slug: "mine"
    assert_redirected_to edit_account_signup_form_url(@form)
    form = @form.reload
    assert_equal %w[H I B C S M Yes T TM] + ["the Sunday notes"],
      form.values_at(:headline, :intro, :button_label, :consent_line, :confirmation_subject, :confirmation_message, :confirmation_button, :thanks_heading, :thanks_message, :public_name)
    assert_equal %w[one two], form.tags
    assert_equal %w[which_city which_city_2 pets], form.extra_fields.pluck("key")
    assert_equal [false, true, "published", @form.slug], [form.ask_first_name, form.confirmation_required, form.status, form.slug]

    save extra_fields: {"0" => {key: "which_city", label: "Your town"}}
    assert_equal [{"key" => "which_city", "label" => "Your town"}], form.reload.extra_fields, "a new label keeps the key"
    save
    assert_equal [[], []], form.reload.values_at(:extra_fields, :tags)
  end

  test "questions of every kind" do
    save first_name_required: "1", extra_fields: {
      "0" => {key: "", label: "Topics", kind: "choose_several", required: "1", choices: "Roses\r\n\r\n Herbs, fresh \r\nTrees"},
      "9" => {key: "", label: "I agree", kind: "checkbox", choices: "left over"},
      "3" => {key: "", label: "", kind: "short_text", choices: ""},
      "4" => {key: "", label: "Your story", kind: "long_text"}
    }
    assert_response :see_other
    assert_equal [
      {"key" => "topics", "label" => "Topics", "kind" => "choose_several", "required" => true, "choices" => ["Roses", "Herbs, fresh", "Trees"]},
      {"key" => "i_agree", "label" => "I agree", "kind" => "checkbox"},
      {"key" => "your_story", "label" => "Your story", "kind" => "long_text"}
    ], @form.reload.extra_fields
    assert @form.first_name_required

    save extra_fields: {"0" => {key: "", label: "Size", kind: "choose_one", choices: "S"}}
    assert_response :unprocessable_content
    assert_select "[role=alert]", text: /Question 1 \(Size\) needs 2 to 20 choices\./
    assert_select "ol textarea", text: "S"
  end

  test "a message or a web page" do
    save after: "url", redirect_url: "https://shop.example/thanks"
    assert_equal "https://shop.example/thanks", @form.reload.redirect_url
    save after: "url", redirect_url: "http://shop.example"
    assert_response :unprocessable_content
    assert_select "[role=alert]", text: /starting https/
    assert_select "input[name=after][value=url][checked]"
    save after: "message", redirect_url: "https://shop.example/thanks"
    assert_nil @form.reload.redirect_url
  end

  test "a mistake keeps what was typed and saves nothing" do
    save headline: "", intro: "New intro"
    assert_response :unprocessable_content
    assert_select "textarea", text: /New intro/
    assert_nil @form.reload.intro
    get account_signup_form_url(@form)
    assert_redirected_to edit_account_signup_form_url(@form)
  end

  test "publishing saves first, and says what is missing" do
    draft = signup_form(name: "New", sender_address: nil)
    get edit_account_signup_form_url(draft)
    assert_select "[data-signup-form-target=checklist]", text: /Fix before publishing\s+1 of 2.*No sender address/m

    save draft, press: "publish", headline: "Changed"
    follow_redirect!
    assert_includes response.body, "Saved, but not published. No sender address."
    assert_equal ["Changed", "draft"], draft.reload.values_at(:headline, :status)

    save draft, press: "publish", sender_address_id: @sender.id
    assert draft.reload.published?
    save draft, press: "close"
    assert draft.reload.status == "closed"
  end

  test "the test email goes to the person who asks" do
    save press: "test", confirmation_message: "Fresh words"
    assert_equal [@user.email], @calls
    assert_includes html_of(@emails.sole), "Fresh words"
    assert_equal "[TEST] Please confirm your email", @emails.sole.dig(:content, :simple, :subject, :data)
    assert_equal 0, Signup.count
  end

  test "the preview shows the real pages with what is typed, and saves nothing" do
    post preview_account_signup_form_url(@form), params: {after: "message", signup_form: {headline: "Typed <b>now</b>", thanks_heading: "Hooray", confirmation_message: "Fresh words",
                                                                                          confirmation_subject: "Typed subject", public_name: "the notes", extra_fields: {"0" => {label: "City"}}, sender_address_id: ""}}
    assert_response :ok
    shown = response.parsed_body
    assert_includes shown.dig("page", "html"), "Typed &lt;b&gt;now&lt;/b&gt;"
    assert_includes shown.dig("page", "html"), "City"
    assert_no_match(/name="stamp"|notes_2|<script/, shown.dig("page", "html"))
    assert_includes shown.dig("done", "html"), "Hooray"
    assert_includes shown.dig("email", "html"), "Fresh words"
    assert_includes shown.dig("email", "html"), "added to the notes."
    assert_equal "Subject: Typed subject", shown.dig("email", "bar")
    assert_includes shown["checklist"], "No sender address"
    assert_equal ["One good email every Sunday.", @sender], [@form.reload.headline, @form.sender_address]

    post preview_account_signup_form_url(@form), params: {signup_form: {headline: "", thanks_heading: "", confirmation_message: "{{ x"}}
    assert_response :ok, "half-typed words don't break it"
  end

  test "only a form nobody has used can be deleted" do
    delete account_signup_form_url(@form)
    assert SignupForm.exists?(@form.id), "published"
    @form.close!
    signup = @form.signups.create!(team: @team, email: "a@list.example")
    delete account_signup_form_url(@form)
    assert SignupForm.exists?(@form.id)
    signup.destroy!
    delete account_signup_form_url(@form)
    assert_redirected_to account_team_signup_forms_url(@team)
    assert_not SignupForm.exists?(@form.id)
  end
end
