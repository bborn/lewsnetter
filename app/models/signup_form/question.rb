# One question on a sign-up form, from a row of SignupForm#extra_fields:
#
#   {"key" => "city", "label" => "Where do you live?"}
#   {"key" => "topics", "label" => "What do you like?", "kind" => "choose_several",
#    "choices" => ["Roses", "Vegetables"], "required" => true}
#
# The answer is saved as the custom attribute `key`: text, a list of choices, or
# true or false. Segments, and the CSV of subscribers, know all three.
class SignupForm::Question
  # Text is the kind a row has when it doesn't say.
  KINDS = {
    "short_text" => "Short text",
    "long_text" => "Long text",
    "choose_one" => "Choose one",
    "choose_several" => "Choose several",
    "checkbox" => "Checkbox"
  }.freeze
  KEY = /\A[a-z][a-z0-9_]{0,39}\z/
  MAX_LABEL = 200
  MAX_CHOICES = 20
  MAX_CHOICE = 100
  MAX_LENGTH = {"short_text" => Signup::MAX_TEXT, "long_text" => 1000}.freeze

  attr_reader :key, :label, :kind, :choices

  # The rows as we save them. Nil when they aren't rows of questions at all.
  def self.tidy(rows)
    return unless rows.is_a?(Array) && rows.all?(Hash)

    rows = rows.map(&:stringify_keys)
    rows.map { new(it).to_h } if rows.all? { (it.keys - %w[key label kind required choices]).empty? }
  end

  # False is an answer: "no". Only nothing at all isn't.
  def self.answered?(value) = value == false || value.present?

  def initialize(row)
    @key = row["key"].to_s
    @label = row["label"].to_s.squish
    @kind = row["kind"].presence || "short_text"
    @required = row["required"] == true
    @choices = choices? ? Array(row["choices"]).map { it.to_s.squish }.reject(&:empty?) : []
  end

  def required? = @required

  def choices? = kind.in?(%w[choose_one choose_several])

  # What an answer is saved as.
  def answer_type = {"choose_several" => "array", "checkbox" => "boolean"}.fetch(kind, "string")

  # Many choices are a menu, a few are all in sight.
  def menu? = kind == "choose_one" && choices.size > 5

  def max_length = MAX_LENGTH[kind]

  def to_h
    {
      "key" => key, "label" => label, "kind" => (kind unless kind == "short_text"),
      "required" => (true if required?), "choices" => (choices if choices?)
    }.compact
  end

  # Why the owner can't have it like this.
  def problems
    [
      ("needs a key of small letters, digits and _, starting with a letter" unless key.match?(KEY)),
      ("needs a label of 1 to #{MAX_LABEL} characters" unless label.length.between?(1, MAX_LABEL)),
      ("has a kind we don't know. Use #{KINDS.keys.join(", ")}" unless KINDS.key?(kind)),
      ("needs 2 to #{MAX_CHOICES} choices" if choices? && !choices.size.between?(2, MAX_CHOICES)),
      ("has the same choice twice" if choices.uniq.size < choices.size),
      ("has a choice of over #{MAX_CHOICE} characters" if choices.any? { it.length > MAX_CHOICE })
    ].compact
  end

  # The answer in what a stranger's browser sent, which can be anything. Nil
  # when there is none.
  def read(sent)
    case kind
    when "short_text", "choose_one" then Signup.tidy(sent).presence
    when "long_text" then Signup.tidy_lines(sent).presence
    when "choose_several"
      picked = Array(sent.is_a?(Array) ? sent.first(MAX_CHOICES + 1) : sent).map { Signup.tidy(it) }.reject(&:empty?).uniq
      # In the form's order. One that isn't the form's own stays, for `mistake`.
      (choices & picked).concat(picked - choices).presence
    when "checkbox"
      {"1" => true, "0" => false}[sent.is_a?(Array) ? sent.last : sent]
    end
  end

  # What to tell the person who answered, nil when it's fine.
  def mistake(answer)
    if required? && (answer.nil? || answer == false)
      {"checkbox" => "Tick this box to sign up.", "choose_one" => "Choose one.", "choose_several" => "Choose at least one."}.fetch(kind, "Fill this in.")
    elsif choices? && (Array(answer) - choices).any?
      "Choose from the list."
    elsif max_length && answer
      Signup.text_mistake(answer, max_length)
    end
  end
end
