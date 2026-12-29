# frozen_string_literal: true

require "open3"

module EmailBlocks
  # One long-lived Node process per Ruby process, running
  # lib/email_blocks/worker.mjs. Requests go one at a time, one JSON line each
  # way. A process that dies or answers nonsense is replaced and the request
  # is tried once more. One that hangs is replaced too, but not asked again.
  class Worker
    TIMEOUT = 10
    SCRIPT = Rails.root.join("lib/email_blocks/worker.mjs").to_s

    class Unavailable < Error; end

    LOCK = Mutex.new
    private_constant :LOCK

    def self.instance
      LOCK.synchronize do
        @instance ||= new.tap { |worker| at_exit { worker.stop } }
      end
    end

    def initialize(command: nil, timeout: TIMEOUT)
      @command = command
      @timeout = timeout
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
      @stdin = @stdout = @process = nil
    end

    private

    def exchange(request)
      start unless running?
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
    end

    def command
      @command ||= [node, SCRIPT, mjml_package]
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
