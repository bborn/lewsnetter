module CampaignSetupHelper
  # "connect Amazon SES and verify a sender address", each a link to where it's done.
  def setup_sentence(setup)
    parts = setup.steps.map { |step| step.url ? link_to(step.text, step.url, class: "underline") : step.text }
    safe_join([safe_join(parts[0..-2], ", "), parts.last].compact_blank, " and ")
  end
end
