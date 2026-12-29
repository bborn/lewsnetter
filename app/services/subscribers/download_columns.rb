# The headings and cells of the CSV that Subscribers::Download writes and
# Subscribers::DownloadFormat reads back.
module Subscribers::DownloadColumns
  FIXED = %w[external_id email name status status_changed_at tags created_at].freeze

  # A CSV has no types, so the heading of a custom field says what is in it.
  # Text has no ending, unless its name would then look like something else.
  ENDINGS = {number: " (number)", yes_no: " (yes/no)", json: " (JSON)", text: " (text)"}.freeze

  # A spreadsheet runs a cell that starts with one of these. The apostrophe
  # stops that. Cells that have apostrophes before it already get one more, so
  # taking one off always gives back what was there.
  COULD_RUN = /\A'*[=+\-@\t\r\n]/

  module_function

  def guard(text) = text&.match?(COULD_RUN) ? "'#{text}" : text

  def unguard(text) = (text&.start_with?("'") && text.match?(COULD_RUN)) ? text[1..] : text

  def heading(name, kind)
    plain = kind == :text && name.present? && !name.end_with?(*ENDINGS.values) && !FIXED.include?(name.strip.downcase)
    guard(plain ? name : "#{name}#{ENDINGS.fetch(kind)}")
  end

  # [name, kind]
  def read_heading(heading)
    heading = unguard(heading.to_s)
    kind, ending = ENDINGS.find { |_, ending| heading.end_with?(ending) }
    kind ? [heading.delete_suffix(ending), kind] : [heading, :text]
  end

  # What a value is. Nil fits every kind.
  def kind_of(value)
    case value
    when nil then nil
    when String then :text
    when Numeric then :number
    when true, false then :yes_no
    else :json
    end
  end

  def cell(value, kind)
    return if value.nil?

    case kind
    when :text then guard(value)
    when :yes_no then value ? "yes" : "no"
    else JSON.generate(value)
    end
  end

  # What someone typed over it in a spreadsheet stays as text.
  def read_cell(text, kind)
    return if text.nil?

    case kind
    when :text then unguard(text)
    when :yes_no then {"yes" => true, "no" => false}.fetch(text.strip.downcase, text)
    else JSON.parse(text)
    end
  rescue JSON::ParserError
    text
  end

  # One, "Two, too". Subscribers::ImportFormat#tags splits it.
  def tags_cell(tags)
    guard(tags.map { |tag| tag.match?(/[",]|\A\s|\s\z/) ? %("#{tag.gsub('"', '""')}") : tag }.join(", "))
  end
end
