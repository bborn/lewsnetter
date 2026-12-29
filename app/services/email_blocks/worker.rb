# frozen_string_literal: true

require "open3"

module EmailBlocks
  # One Node process per Ruby process, running lib/email_blocks/worker.mjs. It
  # compiles block emails and, through MjmlCompiler, MJML ones. It takes about
  # 140 MB, so it quits after IDLE without work and the next request starts
  # another. Requests go one at a time, one JSON line each
  # way. A process that dies or answers nonsense is replaced and the request
  # is tried once more. One that hangs is replaced too, but not asked again.
  class Worker
    TIMEOUT = 10
    IDLE = 5.minutes
    # A fresh process now and then, in case a library holds on to memory.
    MAX_REQUESTS = 5_000
    SCRIPT = Rails.root.join("lib/email_blocks/worker.mjs").to_s

    class Unavailable < Error; end

    LOCK = Mutex.new
    private_constant :LOCK

    def self.instance
      LOCK.synchronize do
        @instance ||= new.tap { |worker| at_exit { worker.stop } }
      end
    end

    def initialize(command: nil, timeout: TIMEOUT, idle: IDLE, max_requests: MAX_REQUESTS)
      @command = command
      @timeout = timeout
      @idle = idle
      @max_requests = max_requests
      @lock = Mutex.new
      @last_id = 0
    end

    def call(request)
      @lock.synchronize do
        attempts = 0
        begin
          exchange(request)
        rescue IO::TimeoutError
          # Trying again would hold up everyone else waiting for the lock.
          stop
          raise Unavailable, "The email compiler took longer than #{@timeout} seconds"
        rescue IOError, SystemCallError, JSON::ParserError => e
          stop
          retry if (attempts += 1) < 2
          raise Unavailable, "The email compiler isn't answering (#{e.class}: #{e.message})"
        end
      end
    end

    def stop
      [@stdin, @stdout].compact.each { |io| io.close unless io.closed? }
      if @process&.alive? && @pid == Process.pid
        Process.kill("KILL", @process.pid)
        @process.join
      end
    rescue Errno::ESRCH
      nil
    ensure
      @stdin = @stdout = @process = @requests = nil
    end

    private

    def exchange(request)
      stop if running? && @requests >= @max_requests
      start unless running?
      @requests += 1
      id = (@last_id += 1)
      # script_safe escapes U+2028 and U+2029, which Node counts as line ends.
      @stdin.puts(JSON.generate(request.merge(id: id), script_safe: true))
      line = @stdout.gets or raise EOFError, "it stopped"
      reply = JSON.parse(line)
      raise IOError, "answered out of turn" unless reply["id"] == id
      raise Error, reply["error"] unless reply["ok"]
      reply
    end

    # After a fork the pipes belong to the parent, so the child starts its own.
    def running?
      @process&.alive? && @pid == Process.pid
    end

    def start
      # Node ends when its input closes, when we stop it, or when this process
      # is gone: worker.mjs watches for that, because a forked child can hold
      # the input open.
      #
      # Nothing in the compiler needs our environment, which holds secrets.
      @stdin, @stdout, @process = Open3.popen2({"PATH" => ENV["PATH"], "HOME" => ENV["HOME"]}, *command, unsetenv_others: true)
      @stdin.sync = true
      @stdin.timeout = @stdout.timeout = @timeout
      @pid = Process.pid
      @requests = 0
    end

    # The small semi-space keeps Node from holding memory it doesn't need.
    def command
      @command ||= [node, "--max-semi-space-size=4", SCRIPT, mjml_package, @idle.to_f.to_s]
    end

    # MJML is the copy mjml-rails already uses, so there is one version.
    def mjml_package
      binary = Mjml.mjml_binary.to_s
      global = File.expand_path("../..", File.realpath(binary)) if File.file?(binary)
      [global, Rails.root.join("node_modules/mjml").to_s].compact.find { |dir| File.file?(File.join(dir, "package.json")) } ||
        raise(Unavailable, "MJML isn't installed")
    end

    def node
      beside_mjml = File.join(File.dirname(Mjml.mjml_binary.to_s), "node")
      ENV["NODE_BIN"].presence || (File.executable?(beside_mjml) ? beside_mjml : "node")
    end
  end
end
