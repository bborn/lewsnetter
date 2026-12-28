# Finds a sender's postal address in the text of an email. CAN-SPAM requires
# one in every marketing email.
#
# Both checks compare lists of words, in the same short form the post office
# uses ("123 Main Street, Austin, Texas" and "123 MAIN ST AUSTIN TX" read the
# same), and take time in proportion to the length of the text.
module PostalAddress
  # Each state's code, name and the first digits of its ZIP codes.
  US_STATES = {
    "al" => ["alabama", "3"], "ak" => ["alaska", "9"], "az" => ["arizona", "8"], "ar" => ["arkansas", "7"],
    "ca" => ["california", "9"], "co" => ["colorado", "8"], "ct" => ["connecticut", "0"], "de" => ["delaware", "1"],
    "dc" => ["district of columbia", "2"], "fl" => ["florida", "3"], "ga" => ["georgia", "3"], "hi" => ["hawaii", "9"],
    "id" => ["idaho", "8"], "il" => ["illinois", "6"], "in" => ["indiana", "4"], "ia" => ["iowa", "5"],
    "ks" => ["kansas", "6"], "ky" => ["kentucky", "4"], "la" => ["louisiana", "7"], "me" => ["maine", "0"],
    "md" => ["maryland", "2"], "ma" => ["massachusetts", "0"], "mi" => ["michigan", "4"], "mn" => ["minnesota", "5"],
    "ms" => ["mississippi", "3"], "mo" => ["missouri", "6"], "mt" => ["montana", "5"], "ne" => ["nebraska", "6"],
    "nv" => ["nevada", "8"], "nh" => ["new hampshire", "0"], "nj" => ["new jersey", "0"], "nm" => ["new mexico", "8"],
    "ny" => ["new york", "01"], "nc" => ["north carolina", "2"], "nd" => ["north dakota", "5"], "oh" => ["ohio", "4"],
    "ok" => ["oklahoma", "7"], "or" => ["oregon", "9"], "pa" => ["pennsylvania", "1"], "ri" => ["rhode island", "0"],
    "sc" => ["south carolina", "2"], "sd" => ["south dakota", "5"], "tn" => ["tennessee", "3"], "tx" => ["texas", "78"],
    "ut" => ["utah", "8"], "vt" => ["vermont", "0"], "va" => ["virginia", "2"], "wa" => ["washington", "9"],
    "wv" => ["west virginia", "2"], "wi" => ["wisconsin", "5"], "wy" => ["wyoming", "8"],
    "pr" => ["puerto rico", "0"], "vi" => ["virgin islands", "0"], "gu" => ["guam", "9"],
    "as" => ["american samoa", "9"], "mp" => ["northern mariana islands", "9"]
  }.freeze

  PHRASES = US_STATES.to_h { |code, (name, _)| [name, code] }.merge("d c" => "dc", "p o" => "po").freeze
  # Longest first, so "west virginia" isn't read as "virginia".
  PHRASE = /\b(?:#{PHRASES.keys.sort_by { |phrase| -phrase.length }.join("|")})\b/

  SHORT_FORMS = {
    "street" => "st", "saint" => "st", "avenue" => "ave", "av" => "ave", "road" => "rd", "boulevard" => "blvd",
    "drive" => "dr", "lane" => "ln", "court" => "ct", "place" => "pl", "plaza" => "plz", "square" => "sq",
    "parkway" => "pkwy", "highway" => "hwy", "terrace" => "ter", "circle" => "cir", "center" => "ctr",
    "centre" => "ctr", "trail" => "trl", "alley" => "aly", "route" => "rte", "crossing" => "xing",
    "turnpike" => "tpke", "suite" => "ste", "floor" => "fl", "building" => "bldg", "apartment" => "apt",
    "room" => "rm", "north" => "n", "south" => "s", "east" => "e", "west" => "w",
    "one" => "1", "two" => "2", "three" => "3", "four" => "4", "five" => "5",
    "six" => "6", "seven" => "7", "eight" => "8", "nine" => "9", "ten" => "10"
  }.freeze

  STREET_WORDS = %w[
    st ave rd blvd dr ln way ct pl plz sq pkwy hwy ter cir ctr trl aly rte xing tpke broadway loop pike row
    walk wharf pier mall park hill cove point landing camino calle avenida paseo ste fl bldg apt rm unit tower
  ].to_set.freeze

  STREET_NUMBER = /\A\d{1,6}[a-z]?\z/
  # How many words before the state a street address or PO box can start, and
  # how soon after the number its street word comes.
  ADDRESS_WORDS = 25
  STREET_NAME_WORDS = 6

  LINK = %r{(?:https?://|www\.)\S+}i
  # Characters email authors put inside addresses to stop phones linking them.
  INVISIBLE = /[\u00ad\u200b-\u200d\u2060\ufeff]/

  class << self
    # Does the text contain something that reads as a US postal address: a
    # numbered street or a PO box, then a state and one of its ZIP codes?
    def us_address?(text)
      found = words(text)
      found.each_cons(2).with_index.any? do |(state, zip), index|
        zip.match?(/\A\d{5}\z/) && US_STATES.dig(state, 1)&.include?(zip[0]) &&
          street_or_box?(found[[index - ADDRESS_WORDS, 0].max...index])
      end
    end

    # Is this saved address already in the text? Every part with a number has
    # to be there, close together, with nearly all the words around them. An
    # address with no numbers has to match word for word. Better to say no
    # when unsure: the address is then added to the email a second time.
    def include?(text, address)
      wanted = words(address)
      return false if wanted.empty?

      found = words(text)
      numbers, names = wanted.uniq.partition { |word| word.match?(/\d/) }
      return " #{found.join(" ")} ".include?(" #{wanted.join(" ")} ") if numbers.empty?

      before = wanted.index { |word| word.match?(/\d/) } + 3
      length = wanted.size + 6
      found.each_with_index.any? do |word, index|
        numbers.include?(word) && (numbers - found[index, length]).empty? &&
          (names - found[[index - before, 0].max...(index + length)]).size <= names.size / 4
      end
    end

    # A saved address on one line, for a footer.
    def one_line(address)
      address.to_s.lines.map { |line| line.squish.delete_suffix(",") }.reject(&:blank?).join(", ").presence
    end

    private

    def street_or_box?(words)
      words.each_with_index.any? do |word, index|
        if word == "box"
          words[index + 1]&.match?(/\d/)
        elsif word.match?(STREET_NUMBER)
          words[index + 1, STREET_NAME_WORDS].any? { |following| STREET_WORDS.include?(following) }
        end
      end
    end

    # Links are left out: their ids and tracking codes are full of numbers.
    def words(text)
      text.to_s.scrub("").gsub(INVISIBLE, "").gsub(LINK, " ").downcase.scan(/[[:alnum:]]+/).join(" ")
        .gsub(PHRASE, PHRASES).split(" ").map { |word| SHORT_FORMS.fetch(word, word) }
    end
  end
end
