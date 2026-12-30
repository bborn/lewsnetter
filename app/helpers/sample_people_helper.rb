module SamplePeopleHelper
  # "Alice Demo and Bob Demo are samples to try things with. ..." Nil without any.
  def sample_people_line(people)
    names = people.map { |person| person.name.presence || person.email }
    return if names.empty?

    one = names.one?
    "#{names.to_sentence} #{one ? "is a sample" : "are samples"} to try things with. We never email #{one ? "this person" : "them"} or count them as #{one ? "a subscriber" : "subscribers"}."
  end
end
