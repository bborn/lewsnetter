require "test_helper"

class LegalControllerTest < ActionDispatch::IntegrationTest
  setup { @original_stripe_key = ENV["STRIPE_SECRET_KEY"] }
  teardown { ENV["STRIPE_SECRET_KEY"] = @original_stripe_key }

  test "privacy and DPA do not claim subscriber names are encrypted" do
    ["/privacy", "/dpa"].each do |path|
      get path

      assert_response :ok
      assert_no_match(/email \+ name|name \(encrypted|Name<\/strong> — encrypted/, response.body)
    end
  end

  test "terms describe the paid plan when billing is configured" do
    ENV["STRIPE_SECRET_KEY"] = "sk_test_placeholder"

    get "/terms"

    assert_match "The hosted Service is a paid service", response.body
    assert_no_match(/free during a public beta|free beta/, response.body)
  end

  test "terms do not claim a charge when billing is off" do
    ENV.delete("STRIPE_SECRET_KEY")

    get "/terms"

    assert_match "This instance does not charge", response.body
  end
end
