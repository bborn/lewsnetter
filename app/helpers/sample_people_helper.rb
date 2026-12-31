module SamplePeopleHelper
  # "Alice Demo and Bob Demo are samples. ..." Nil without any.
  def sample_people_line(people)
    names = people.map { |person| person.name.presence || person.email }
    return if names.empty?

    "#{names.to_sentence} #{names.one? ? "is a sample" : "are samples"}. We never email samples or count them as subscribers."
  end
end
