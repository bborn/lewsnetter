# Monthly list prices for the public cost page (/data/newsletter-sending-cost).
# Read from each vendor's own pricing page. When you refresh a price, open the
# page, set its slider to every list size, and update CHECKED_ON.
class NewsletterCostComparison
  LIST_SIZES = [1_000, 5_000, 10_000, 25_000, 50_000].freeze
  EMAILS_PER_SUBSCRIBER = 4
  CHECKED_ON = Date.new(2026, 12, 28)

  # `prices` line up with LIST_SIZES; nil means the plan isn't sold at that size.
  # `own_ses` rows hold the tool's price only: Amazon's sending is added on top.
  Row = Struct.new(:name, :plan, :url, :prices, :note, :own_ses, keyword_init: true)

  VENDORS = [
    Row.new(name: "Flodesk", plan: "Email", url: "https://flodesk.com/pricing", prices: [46, 46, 46, 46, 46]),
    Row.new(name: "Kit", plan: "Creator", url: "https://kit.com/pricing", prices: [39, 89, 139, 199, 379], note: 1),
    Row.new(name: "beehiiv", plan: "Lite", url: "https://www.beehiiv.com/pricing", prices: [59, 109, 139, 199, 299], note: 2),
    Row.new(name: "MailerLite", plan: "Comfort", url: "https://www.mailerlite.com/pricing", prices: [19, 49, 89, 179, 319]),
    Row.new(name: "Brevo", plan: "Starter", url: "https://www.brevo.com/pricing/", prices: [17, 32, 46, 82, nil], note: 3),
    Row.new(name: "Buttondown", url: "https://buttondown.com/pricing", prices: [9, 29, 79, 239, 319]),
    Row.new(name: "EmailOctopus", plan: "Pro", url: "https://emailoctopus.com/pricing", prices: [13.5, 31.5, 44.5, 94.5, 178], note: 4),
    Row.new(name: "EmailOctopus", plan: "Connect Pro, your own SES, plus Amazon", url: "https://emailoctopus.com/pricing-connect", prices: [11.5, 26, 33.5, 56, 100], own_ses: true),
    Row.new(name: "Mailchimp", plan: "Essentials", url: "https://mailchimp.com/pricing/marketing/", prices: [26.5, 75, 110, 270, 385], note: 5),
    Row.new(name: "Mailchimp", plan: "Standard", url: "https://mailchimp.com/pricing/marketing/", prices: [45, 100, 135, 310, 450], note: 5)
  ].freeze

  def self.emails(list_size)
    list_size * EMAILS_PER_SUBSCRIBER
  end

  # `hosted_price` and `ses_rate` (dollars per 1,000 emails) come from
  # MarketingHelper, so this page can't disagree with /pricing.
  def initialize(hosted_price:, ses_rate:, app_name:)
    @hosted_price = hosted_price
    @ses_rate = ses_rate
    @app_name = app_name
  end

  def rows
    @rows ||= [
      *VENDORS.map { |row| row.own_ses ? with_amazon(row) : row },
      with_amazon(Row.new(name: @app_name, plan: "hosted, your own SES, plus Amazon", url: "/pricing",
        prices: LIST_SIZES.map { @hosted_price })),
      amazon_alone
    ]
  end

  # Lowest and highest price of the email tools for one list size. Amazon alone
  # isn't one: it only sends.
  def range(list_size)
    (rows - [amazon_alone]).filter_map { |row| row.prices[LIST_SIZES.index(list_size)] }.minmax
  end

  # Amazon's sending charge for a month.
  def amazon(list_size, rate: @ses_rate)
    (self.class.emails(list_size) / 1000.0 * rate).round(2)
  end

  private

  def amazon_alone
    Row.new(name: "Amazon SES", plan: "alone (sends mail, nothing else)", url: "https://aws.amazon.com/ses/pricing/",
      prices: LIST_SIZES.map { |size| amazon(size) })
  end

  def with_amazon(row)
    row.dup.tap { |copy| copy.prices = row.prices.zip(LIST_SIZES).map { |price, size| (price + amazon(size)).round(2) } }
  end
end
