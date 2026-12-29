require "application_system_test_case"
require "support/host_settings"
require "support/signup_forms"

# Pasted code on a site that isn't ours, in a browser.
class SignupEmbedSystemTest < ApplicationSystemTestCase
  include SignupForms
  include HostSettings

  # What Wix puts around pasted code, as its own pages have it.
  WIX = "allow-same-origin allow-forms allow-popups allow-scripts allow-pointer-lock"

  setup do
    set("CUSTOMER_DOMAIN" => "links.localhost")
    @server = Capybara::Server.new(app, port: nil).boot
    @form.update!(extra_fields: [{key: "topics", label: "Topics", kind: "choose_several", choices: %w[Roses Trees], required: true}])
    travel_back
  end

  teardown do
    page.driver.browser.logs.get(:browser)
    @blog&.close
  end

  # A site of its own, on another host.
  def blog(style, frame: false)
    code = Signups::Embed.new(@form, style).html.sub("https://#{@form.host}/", "http://#{@form.host}:#{@server.port}/")
    @blog = TCPServer.new("127.0.0.1", 0)
    pages = {"/" => "<!doctype html><title>Blog</title><h1>My blog</h1>#{code}"}
    if frame # from a host of its own, like Wix does it
      pages = {"/" => %(<!doctype html><title>Blog</title><h1>My blog</h1><iframe sandbox="#{WIX}" width="600" height="700" src="http://frame.localhost:#{@blog.addr[1]}/code"></iframe>),
               "/code" => "<!doctype html>#{code}"}
    end
    # A thread for each: Chrome opens connections it says nothing on.
    Thread.new(@blog) do |server|
      loop { Thread.new(server.accept) { |client| answer(client, pages) } }
    rescue IOError
      nil
    end
    visit "http://blog.localhost:#{@blog.addr[1]}/"
    assert_text "My blog"
  end

  def answer(client, pages)
    site = pages[client.gets.to_s.split[1]].to_s
    client.write "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: #{site.bytesize}\r\nConnection: close\r\n\r\n#{site}"
  rescue SystemCallError
    nil # the browser hung up
  ensure
    client.close
  end

  def sign_up_there(email)
    fill_in "Email", with: email
    check "Trees"
    window_opened_by { click_on "Sign up" }
  end

  test "the card and the plain one send people to our page in a new tab" do
    Signups::Embed::STYLES.each_with_index do |style, n|
      @blog&.close
      blog(style)
      tab = sign_up_there("p#{n}@list.example")
      within_window(tab) { assert_text "Check your email" }
      tab.close
      assert_equal ["p#{n}@list.example", "blog.localhost", {"topics" => ["Trees"]}], last_signup.values_at(:email, :source_host, :fields)
    end
  end

  test "it works in Wix's frame, and a forgotten answer is asked for on our page" do
    blog("card", frame: true)
    tab = nil
    within_frame(find("iframe")) do
      find("input[type=email]").click # ChromeDriver types only into a frame that has the focus
      fill_in "Email", with: "wix@list.example"
      tab = window_opened_by { click_on "Sign up" }
    end
    within_window(tab) do
      assert_text "Choose at least one."
      check "Roses"
      sleep 3.1
      click_on "Sign up"
      assert_text "Check your email"
    end
    tab.close
    assert_equal ["wix@list.example", {"topics" => ["Roses"]}], last_signup.values_at(:email, :fields)
  end
end
