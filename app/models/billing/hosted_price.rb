# The one hosted plan on sale, as named by `pro.price` in
# config/models/billing/products.yml.
module Billing::HostedPrice
  def self.current
    Billing::Price.find(Billing::Product.find("pro").price)
  end

  def self.dollars
    current.amount / 100
  end
end
