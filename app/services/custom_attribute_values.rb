# frozen_string_literal: true

# Every custom attribute that a team's subscribers or companies have, with some
# of its values: {"city" => ["Duluth", "Austin"]}. What the segment builder
# offers and what agents are told both come from here.
#
# The values come from the first rows, and for an attribute that none of those
# have, from the rows that do: after an import, the newest attributes are all
# further down.
class CustomAttributeValues
  # How many rows we look at first, and how many values of any other attribute.
  SAMPLE = 200
  # How many rows SQLite hands over at once.
  STEP = 200
  # With this many attributes, we stop looking for more.
  ENOUGH = 500

  # Where json_extract finds an attribute, whatever its name.
  def self.path(name) = "$.#{JSON.generate(name)}"

  # `rows` are a team's subscribers or companies.
  def initialize(rows, sample: SAMPLE)
    @rows = rows
    @sample = sample
    @sampled = 0
  end

  # How many rows we looked at first.
  attr_reader :sampled

  def call
    first = @rows.where.not(custom_attributes: {}).limit(@sample).pluck(:custom_attributes)
    @sampled = first.size
    values = Hash.new { |names, name| names[name] = [] }
    first.grep(Hash).each { |attrs| attrs.each { |name, value| values[name] << value } }
    add_others(values)
  end

  private

  # Stops at ENOUGH attributes. SQLite goes through the rows once and only
  # hands over those with an attribute we're not done with.
  def add_others(values)
    done = values.keys.to_set
    column = "#{@rows.klass.quoted_table_name}.custom_attributes"
    objects = @rows.where("json_type(#{column}) = 'object'").order(:id).limit(STEP)
    last_id = 0
    while last_id && values.size < ENOUGH
      found = objects.where(id: (last_id + 1)..)
        .where("EXISTS (SELECT 1 FROM json_each(#{column}) AS pair WHERE pair.key NOT IN (SELECT value FROM json_each(?)))", done.to_a.to_json)
        .pluck(:id, :custom_attributes)
      found.each do |_, attrs|
        attrs.each do |name, value|
          next if done.include?(name) || (values.size >= ENOUGH && !values.key?(name))
          values[name] << value
          done << name if values[name].size >= @sample
        end
      end
      last_id = (found.last.first if found.size == STEP)
    end
    values
  end
end
