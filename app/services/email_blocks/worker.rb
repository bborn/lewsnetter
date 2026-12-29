# frozen_string_literal: true

require "open3"

module EmailBlocks
  # A long-lived Node process running lib/email_blocks/worker.mjs. `instance` is
  # the one a Ruby process shares; use it through Compiler. It takes about
  # 140 MB, so it quits after IDLE without work and the next request starts
  # another. Requests go one at a time, one JSON line each way. A process that
  # dies or answers nonsense is replaced and the request is tried once more. One
  # that hangs is replaced too, but not asked again.
  #
  # Unavailable: it can't be started, or gets stuck while starting. TooSlow and
  # Died: it started, but this request took too long or ended it twice.
  class Worker
    # Everyone waits while one email compiles. A very large one takes under half
    # a second. Starting Node doesn't count: that can take 2 on a busy machine.
    TIMEOUT = 1.5
    START_TIMEOUT = 10
    IDLE = 5.minutes
    # A fresh process now and then, in case a library holds on to memory.
    MAX_REQUESTS = 5_000
    SCRIPT = Rails.root.join("lib/email_blocks/worker.mjs").to_s

    class Unavailable < Error; end

    class Died < Unavailable; end

    # The message is for the author.
    class TooSlow < Error
      def initialize(message = "This email takes too long to build. Make it shorter or simpler, then send again.") = super
    end

    LOCK = Mutex.new
    private_constant :LOCK

    def self.instance
      LOCK.synchronize do
        @instance ||= new.tap { |worker| at_exit { worker.stop } }
      end
    end

    # How long the last request took, without starting Node.
    attr_reader :seconds

    def initialize(command: nil, timeout: TIMEOUT, start_timeout: START_TIMEOUT, idle: IDLE, max_requests: MAX_REQUESTS)
      @command = command
      @timeout = timeout
      @start_timeout = start_timeout
      @idle = idle
      @max_requests = max_requests
      @lock = FairLock.new
      @last_id = 0
    end

    def call(request)
      @lock.synchronize do
        attempts = 0
        begin
          started = false
          get_ready
          started = true
          exchange(request)
        rescue IO::TimeoutError
          # Trying again would hold up everyone else waiting for the lock.
          stop
          raise TooSlow if started
          raise Unavailable, "The email compiler took too long to start"
        rescue IOError, SystemCallError, JSON::ParserError => e
          stop
          retry if (attempts += 1) < 2
          raise (started ? Died : Unavailable), "The email compiler isn't answering (#{e.class}: #{e.message})"
        end
      end
    end

    # In a forked child this only closes the child's ends of the pipes: the
    # thread behind `alive?` doesn't survive a fork, so the parent keeps its Node.
    def stop
      [@stdin, @stdout].compact.each { |io| io.close unless io.closed? }
      if running?
        Process.kill("KILL", @process.pid)
        @process.join
      end
    rescue Errno::ESRCH
      nil
    ensure
      @stdin = @stdout = @process = @requests = nil
    end

    private

    def get_ready
      stop if running? && @requests >= @max_requests
      start unless running?
    end

    def exchange(request)
      @requests += 1
      asked = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      reply = ask(@stdin, @stdout, request)
      @seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - asked
      raise Error, reply["error"] unless reply["ok"]
      reply
    end

    def ask(stdin, stdout, request)
      id = (@last_id += 1)
      # script_safe escapes U+2028 and U+2029, which Node counts as line ends.
      stdin.puts(JSON.generate(request.merge(id: id), script_safe: true))
      line = stdout.gets or raise EOFError, "it stopped"
      reply = JSON.parse(line)
      raise IOError, "answered out of turn" unless reply["id"] == id
      reply
    end

    # After a fork the pipes belong to the parent, so the child starts its own.
    def running?
      @process&.alive?
    end

    def start
      # Node ends when its input closes, when we stop it, or when this process
      # is gone: worker.mjs watches for that, because a forked child can hold
      # the input open.
      #
      # Nothing in the compiler needs our environment, which holds secrets.
      stdin, stdout, process = Open3.popen2({"PATH" => ENV["PATH"], "HOME" => ENV["HOME"]}, *command, unsetenv_others: true)
      stdin.sync = true
      stdin.timeout = stdout.timeout = @start_timeout
      ask(stdin, stdout, {action: "warm"})
      stdin.timeout = stdout.timeout = @timeout
      @requests = 0
      @stdin, @stdout, @process = stdin, stdout, process
    ensure
      # Kept only once it is ready. One that got stuck on the way is ended here.
      if process && !@process.equal?(process)
        [stdin, stdout].each(&:close)
        Process.kill("KILL", process.pid) if process.alive?
      end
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
