require "test_helper"

# Without a real price ID every checkout fails, so this blocks a merge (and the
# deploy, which runs the suite first) until the placeholder is replaced.
class StripePriceIdsTest < ActiveSupport::TestCase
  test "config/deploy.yml has a Stripe price ID for every price in products.yml" do
    # deploy.yml is ERB over YAML, so read the lines instead of parsing it.
    env = Rails.root.join("config/deploy.yml").read.scan(/^\s+(STRIPE_PRODUCT_\w+): (\S+)$/).to_h

    ids = Billing::Price.all.map do |price|
      key = Billing::Stripe::PriceAdapter.new(price).env_key
      assert_match(/\Aprice_[A-Za-z0-9]+\z/, env[key].to_s, "#{key} in config/deploy.yml is not a Stripe price ID")
      env[key]
    end
    assert_equal ids.uniq, ids, "two prices share one Stripe price ID"
  end
end
