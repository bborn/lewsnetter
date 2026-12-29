require "test_helper"
require "support/signup_forms"

# How often a form is seen, and what comes of it.
class SignupNumbersTest < ActionDispatch::IntegrationTest
  include SignupForms

  BROWSER = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

  def look(address = path, agent: BROWSER, ip: "203.0.113.200", **headers)
    get address, headers: {"User-Agent" => agent, "REMOTE_ADDR" => ip}.merge(headers.transform_keys(&:to_s))
  end

  def numbers(form = @form) = Signups::Numbers.new([form])[form]

  def signup(email, state, at: Time.current, form: @form)
    form.signups.create!(team: @team, email: email, state: state, created_at: at, block_reason: ("no_mail" if state == "blocked"))
  end

  test "the page and the picture in pasted code count, and set no cookie" do
    2.times { look }
    look "#{path}/seen.gif"
    assert_equal ["image/gif", "no-store"], [response.media_type, response.headers["cache-control"]]
    assert_nil response.headers["set-cookie"]
    assert_equal 3, numbers.views
    assert_equal [[Time.current.utc.to_date, 3]], @form.days.pluck(:day, :views)
  end

  test "what isn't somebody looking doesn't count" do
    look agent: "Googlebot/2.1"
    look agent: "Mozilla/5.0 (compatible; bingbot/2.0; +http://www.bing.com/bingbot.htm)"
    look agent: "Mozilla/5.0 AppleWebKit/537.36 (KHTML, like Gecko; compatible; GPTBot/1.2; +https://openai.com/gptbot)"
    look agent: "Mozilla/5.0 (compatible; AhrefsBot/7.0)"
    look agent: ""
    look "Sec-Purpose": "prefetch;prerender"
    head path, headers: {"User-Agent" => BROWSER}
    look "#{path}/sent"
    look "#{path}/style.css"
    draft = signup_form
    look "#{path(draft)}/seen.gif"
    assert_response :not_found
    @form.close!
    look
    look "#{path}/seen.gif"
    assert_response :ok
    assert_equal 0, SignupFormDay.count
  end

  test "a phone whose name has bot in it is a person" do
    look agent: "Mozilla/5.0 (Linux; Android 10; CUBOT X30) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36"
    assert_equal 1, numbers.views
  end

  test "one visitor can't fill the numbers" do
    25.times { look }
    look ip: "203.0.113.201"
    assert_equal 21, numbers.views
  end

  test "a view that can't be counted doesn't stop the page" do
    original = SignupFormDay.method(:upsert)
    SignupFormDay.define_singleton_method(:upsert) { |*, **| raise ActiveRecord::StatementTimeout, "busy" }
    look
    assert_response :ok
  ensure
    SignupFormDay.define_singleton_method(:upsert, original)
  end

  test "30 days, the 30 before, and each address once" do
    today = Time.current.utc.to_date
    {0 => 10, 29 => 5, 30 => 4, 59 => 3, 60 => 100}.each { |ago, views| @form.days.create!(day: today - ago, views: views) }
    2.times { signup("a@list.example", "waiting") }
    signup("a@list.example", "confirmed")
    signup("b@list.example", "waiting")
    signup("c@list.example", "added")
    signup("d@list.example", "blocked")
    signup("e@list.example", "confirmed", at: 31.days.ago)
    row = numbers
    assert_equal [15, 7, 3, 2, 1], [row.views, row.views_before, row.signups, row.confirmed, row.not_confirmed]
    assert_in_delta 0.2, row.signup_rate
    assert_in_delta 0.667, row.confirmed_rate, 0.001

    empty = signup_form(name: "Second")
    assert_equal [nil, nil], [numbers(empty).signup_rate, numbers(empty).confirmed_rate]
    signup("a@list.example", "waiting", form: empty)
    assert_nil numbers(empty).signup_rate, "more sign-ups than views"
    assert_equal 4, Signups::Numbers.new([@form, empty]).total.signups
  end

  test "the tool and the list" do
    @form.days.create!(day: Time.current.utc.to_date, views: 1200)
    3.times { signup("p#{it}@list.example", "confirmed") }
    tool = ->(**arguments) { Mcp::Tools::SignupForms::Stats.new.invoke(arguments: arguments.stringify_keys, context: Mcp::Tool::Context.new(user: @user, team: @team)) }
    all = tool.call
    assert_equal [1200, 3, 0.0025], all[:signup_forms].sole.values_at(:views, :signups, :signups_per_view)
    assert_equal all, tool.call(id: @form.id)
    assert_no_match(/list\.example/, all.to_json)
    theirs = create(:team).signup_forms.create!(name: "X", headline: "X")
    assert_raises(ActiveRecord::RecordNotFound) { tool.call(id: theirs.id) }

    sign_in @user
    get "/account/teams/#{@team.to_param}/signup_forms"
    assert_equal ["1,200", "3", "3", "0"], css_select("dl dd:first-of-type").map { it.text.squish }
    assert_select "td", text: /1,200/
    @form.destroy!
    assert_equal 0, SignupFormDay.count
  end
end
