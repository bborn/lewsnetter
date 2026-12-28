# Finds a sender's postal address in the text of an email. CAN-SPAM requires
# one in every marketing email.
module PostalAddress
  US_STATES = {
    "AL" => "Alabama", "AK" => "Alaska", "AZ" => "Arizona", "AR" => "Arkansas", "CA" => "California",
    "CO" => "Colorado", "CT" => "Connecticut", "DE" => "Delaware", "DC" => "District of Columbia",
    "FL" => "Florida", "GA" => "Georgia", "HI" => "Hawaii", "ID" => "Idaho", "IL" => "Illinois",
    "IN" => "Indiana", "IA" => "Iowa", "KS" => "Kansas", "KY" => "Kentucky", "LA" => "Louisiana",
    "ME" => "Maine", "MD" => "Maryland", "MA" => "Massachusetts", "MI" => "Michigan", "MN" => "Minnesota",
    "MS" => "Mississippi", "MO" => "Missouri", "MT" => "Montana", "NE" => "Nebraska", "NV" => "Nevada",
    "NH" => "New Hampshire", "NJ" => "New Jersey", "NM" => "New Mexico", "NY" => "New York",
    "NC" => "North Carolina", "ND" => "North Dakota", "OH" => "Ohio", "OK" => "Oklahoma", "OR" => "Oregon",
    "PA" => "Pennsylvania", "PR" => "Puerto Rico", "RI" => "Rhode Island", "SC" => "South Carolina",
    "SD" => "South Dakota", "TN" => "Tennessee", "TX" => "Texas", "UT" => "Utah", "VT" => "Vermont",
    "VA" => "Virginia", "WA" => "Washington", "WV" => "West Virginia", "WI" => "Wisconsin", "WY" => "Wyoming"
  }.freeze

  # A street number or PO box, then within a few lines a state and ZIP code:
  # "123 Main St, Suite 4, Austin, TX 78701", "P.O. Box 9, Reno, Nevada 89501".
  STATE = Regexp.new("(?:#{US_STATES.keys.join("|")}|(?i:#{US_STATES.values.join("|")}))")
  US_ADDRESS = /(?:\b\d{1,6}[A-Za-z]?\b|\bone\b|\bbox\b)(?=.{3,150}?\b#{STATE}\b\.?,?\s{1,3}\d{5}(?:-\d{4})?\b)/im
  # Characters email authors put inside addresses to stop phones linking them.
  INVISIBLE = /[\u00ad\u200b-\u200d\u2060\ufeff]/

  class << self
    # Does the text contain something that reads as a US postal address?
    def us_address?(text)
      normalize(text).match?(US_ADDRESS)
    end

    # Is this saved address already in the text? The numbers and postcode
    # parts have to be there; the wording around them may differ ("St" for
    # "Street"). An address with no digits has to match word for word.
    def include?(text, address)
      wanted = words(address)
      return false if wanted.empty?

      found = words(text)
      numbered = wanted.grep(/\d/)
      return " #{found.join(" ")} ".include?(" #{wanted.join(" ")} ") if numbered.empty?

      (numbered - found).empty?
    end

    # A saved address on one line, for a footer.
    def one_line(address)
      address.to_s.lines.map { |line| line.squish.delete_suffix(",") }.reject(&:blank?).join(", ").presence
    end

    private

    def normalize(text)
      text.to_s.gsub(INVISIBLE, "").gsub(/[[:space:]]/, " ")
    end

    def words(text)
      normalize(text).downcase.scan(/[[:alnum:]]+/)
    end
  end
end
