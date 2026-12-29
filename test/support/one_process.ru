# The app with jobs inside Puma, for test/integration/one_process_test.rb. It
# uses config/puma.rb and the real Solid Queue, on databases of its own.
require_relative "../../config/application"
Rails.application.config.solid_queue.connects_to = {database: {writing: :queue}}
Rails.application.initialize!

class OneProcessTestJob < ActiveJob::Base
  self.queue_adapter = :solid_queue
  NOTES = ENV.fetch("ONE_PROCESS_NOTES")

  def self.note(line) = File.write(NOTES, "#{line}\n", mode: "a")

  def perform(name, seconds)
    note = ->(what) { self.class.note("#{what} #{name}") }
    note.call("start")
    (seconds * 10).to_i.times do
      sleep 0.1
      # Put back means another worker may take it while this thread still runs.
      note.call("put-back") unless SolidQueue::ClaimedExecution.exists?(job_id: provider_job_id)
    end
    note.call("end")
  end
end

# Asks like a campaign does, and hands over to a new job.
class OneProcessTestLongSend < OneProcessTestJob
  def perform(name)
    self.class.note("start #{name}")
    ignore = queue_adapter.stopping?
    600.times do
      sleep 0.1
      next if ignore || !queue_adapter.stopping?

      self.class.note("hand-over #{name}")
      return self.class.set(queue: queue_name).perform_later(name)
    end
  end
end

run lambda { |env|
  _, action, name, seconds = env["PATH_INFO"].split("/")
  case action
  when "send" then OneProcessTestLongSend.set(queue: name).perform_later(name)
  when "enqueue" then OneProcessTestJob.perform_later(name, seconds.to_f)
  when "kill"
    # The first one in config/queue.yml, which runs the default queue.
    name = ObjectSpace.each_object(SolidQueue::Worker).find { it.queues.include?("default") }.name if name == "first-worker"
    Thread.list.select { |thread| thread.name.to_s.start_with?(name) }.each(&:kill)
  end
  [200, {"content-type" => "text/plain"}, ["ok"]]
}
