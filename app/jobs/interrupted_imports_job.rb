# Runs every ten minutes. When a worker is killed, Solid Queue marks its jobs as
# failed without running them, so nothing tells the import. It would say
# "processing" for good.
class InterruptedImportsJob < ApplicationJob
  queue_as :default

  def perform
    SolidQueue::FailedExecution.includes(:job).where(job: {class_name: "ImportSubscribersJob"}).find_each do |failure|
      import = Subscribers::Import.where(status: %w[pending processing]).find_by(id: failure.job.arguments["arguments"].first)
      import&.interrupted!
    end
  end
end
