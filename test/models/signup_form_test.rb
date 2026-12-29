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
    assert_match(/no sender/, form.publish_problems.sole)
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
      extra_fields: [Array.new(4) { {key: "k#{it}", label: "L"} }, [{key: "a", label: "A"}] * 2, [{key: "A b", label: "A"}], [{key: "a", label: ""}],
        [{key: "a"}], [{key: "a", label: "A", type: "file"}], "x", ["x"]],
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

  test "more than 5 bounces in its last 100 emails close it and tell the admins, once" do
    rows = 100.times.map { |n| {team_id: @team.id, signup_form_id: @form.id, email: "p#{n}@list.example", mailbox_digest: n.to_s, state: "waiting", confirmation_sent_at: n.seconds.from_now, created_at: Time.current, updated_at: Time.current} }
    Signup.insert_all!(rows)
    old = @form.signups.create!(team: @team, email: "old@list.example", confirmation_sent_at: 1.day.ago, confirmation_bounced_at: 1.day.ago)
    @form.signups.where.not(id: old.id).limit(5).update_all(confirmation_bounced_at: Time.current)
    @form.close_if_bouncing!
    assert @form.reload.published?

    @form.signups.where(confirmation_bounced_at: nil).first.update!(confirmation_bounced_at: Time.current)
    assert_difference(-> { ActionMailer::Base.deliveries.size }, 1) { 2.times { SignupForm.find(@form.id).close_if_bouncing! } }
    assert_equal ["closed", "bounces"], @form.reload.values_at(:status, :closed_reason)

    travel 1.hour
    @form.publish!
    @form.close_if_bouncing!
    assert @form.reload.published?, "bounces from before it was published again don't count"
    assert_nil @form.closed_reason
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
