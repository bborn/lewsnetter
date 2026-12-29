# Reads a team's website for a brand kit. In the background, so a slow site
# can't hold up a web request.
class ReadBrandJob < ApplicationJob
  queue_as :default

  # Sends run on the same workers. Slow sites must not take all of them.
  limits_concurrency to: 1, key: "read_brand", duration: 1.minute if respond_to?(:limits_concurrency)
  discard_on ActiveJob::DeserializationError

  def perform(reading)
    # Waiting behind other readings past the page's patience: nobody is asking.
    return if reading.status != "waiting" || reading.failed?

    result = BrandFromWebsite.new(reading.website).call
    reading.update!(status: result ? "done" : "failed", result: result)
  rescue PublicFetch::Unreachable
    reading.update!(status: "failed")
  rescue => e
    reading.update!(status: "failed")
    raise e
  end
end
