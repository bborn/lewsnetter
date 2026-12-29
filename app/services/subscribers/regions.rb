# The values that a "State" column has when it is part of an address in the
# US or Canada, as names or codes: without capitals, accents, spaces and
# punctuation.
module Subscribers::Regions
  US = {
    "AL" => "Alabama", "AK" => "Alaska", "AZ" => "Arizona", "AR" => "Arkansas", "CA" => "California",
    "CO" => "Colorado", "CT" => "Connecticut", "DE" => "Delaware", "FL" => "Florida", "GA" => "Georgia",
    "HI" => "Hawaii", "ID" => "Idaho", "IL" => "Illinois", "IN" => "Indiana", "IA" => "Iowa",
    "KS" => "Kansas", "KY" => "Kentucky", "LA" => "Louisiana", "ME" => "Maine", "MD" => "Maryland",
    "MA" => "Massachusetts", "MI" => "Michigan", "MN" => "Minnesota", "MS" => "Mississippi", "MO" => "Missouri",
    "MT" => "Montana", "NE" => "Nebraska", "NV" => "Nevada", "NH" => "New Hampshire", "NJ" => "New Jersey",
    "NM" => "New Mexico", "NY" => "New York", "NC" => "North Carolina", "ND" => "North Dakota", "OH" => "Ohio",
    "OK" => "Oklahoma", "OR" => "Oregon", "PA" => "Pennsylvania", "RI" => "Rhode Island", "SC" => "South Carolina",
    "SD" => "South Dakota", "TN" => "Tennessee", "TX" => "Texas", "UT" => "Utah", "VT" => "Vermont",
    "VA" => "Virginia", "WA" => "Washington", "WV" => "West Virginia", "WI" => "Wisconsin", "WY" => "Wyoming",
    "DC" => "District of Columbia", "AS" => "American Samoa", "GU" => "Guam", "MP" => "Northern Mariana Islands",
    "PR" => "Puerto Rico", "VI" => "Virgin Islands",
    "AA" => "Armed Forces Americas", "AE" => "Armed Forces Europe", "AP" => "Armed Forces Pacific"
  }.freeze

  CANADA = {
    "AB" => "Alberta", "BC" => "British Columbia", "MB" => "Manitoba", "NB" => "New Brunswick",
    "NL" => "Newfoundland and Labrador", "NS" => "Nova Scotia", "NT" => "Northwest Territories", "NU" => "Nunavut",
    "ON" => "Ontario", "PE" => "Prince Edward Island", "QC" => "Quebec", "SK" => "Saskatchewan", "YT" => "Yukon"
  }.freeze

  ALSO = ["Washington DC", "US Virgin Islands", "Newfoundland & Labrador", "Newfoundland", "Yukon Territory"].freeze

  def self.plain(text) = ActiveSupport::Inflector.transliterate(text.to_s).downcase.gsub(/[^a-z]/, "")

  ALL = [US, CANADA].flat_map(&:to_a).flatten.concat(ALSO).to_set { plain(it) }.freeze

  def self.include?(text) = ALL.include?(plain(text))
end
