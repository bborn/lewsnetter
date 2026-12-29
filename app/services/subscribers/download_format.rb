require "csv"

# Our own file, as Subscribers::Download writes it. Unlike other tools' files
# it says exactly what is in it, so everything comes back as it was: names of
# custom fields with their capitals, numbers as numbers, and dates.
class Subscribers::DownloadFormat < Subscribers::ImportFormat
  include Subscribers::DownloadColumns

  OPEN = "r:bom|utf-8"

  # Nil when the file isn't ours. A spreadsheet can save it with other
  # separators.
  def self.of(path)
    first_line = File.open(path, OPEN) { |file| file.gets("\n", 1000) }.to_s.scrub
    separator = [",", ";", "\t"].find { |mark| first_line.match?(/\A#{Regexp.escape(FIXED.join(mark))}(#{Regexp.escape(mark)}|\r?\n?\z)/) }
    new(CSV.open(path, OPEN, col_sep: separator, &:shift), separator) if separator
  end

  def initialize(headings, separator)
    super(FIXED)
    @fields = headings.drop(FIXED.size).map { |heading| read_heading(heading) }
    @separator = separator
  end

  def each_chunk(path, size, &block)
    CSV.foreach(path, OPEN, col_sep: @separator, skip_blanks: true).lazy.drop(1).map { |cells| row(cells) }.each_slice(size, &block)
  end

  def ours? = true

  def name(row) = row[:name]

  def custom_attributes(row) = row[:fields]

  def verdict(row)
    super.with(at: past_time(row[:status_changed_at]))
  end

  private

  def row(cells)
    fixed = columns.zip(cells.first(FIXED.size).map { |cell| unguard(cell) }).to_h.compact
    fields = @fields.zip(cells.drop(FIXED.size)).filter_map { |(name, kind), cell| [name, read_cell(cell, kind)] unless cell.nil? }
    fixed.merge(fields: fields.to_h)
  end
end
