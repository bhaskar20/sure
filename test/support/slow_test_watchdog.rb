# On CI, names a test that runs past SLOW_TEST_SECONDS and prints every thread's backtrace,
# once per test. Parallel workers report progress as dots with no newline, so a stuck test
# otherwise shows up only as a job cancelled at its timeout, with nothing saying which test.
module SlowTestWatchdog
  LIMIT = Integer(ENV.fetch("SLOW_TEST_SECONDS", 120))

  class << self
    def enabled? = ENV["CI"].present?

    def started(name)
      ensure_thread
      @mutex.synchronize { @current = [ name, Process.clock_gettime(Process::CLOCK_MONOTONIC) ] }
    end

    def finished
      @mutex&.synchronize { @current = nil }
    end

    private
      # One thread per process: a parallel worker is a fork, which doesn't inherit threads.
      def ensure_thread
        return if @pid == Process.pid

        @pid = Process.pid
        @mutex = Mutex.new
        @current = nil
        Thread.new do
          reported = nil
          loop do
            sleep 5
            name, since = @mutex.synchronize { @current }
            next if name.nil? || reported == [ name, since ]
            next if Process.clock_gettime(Process::CLOCK_MONOTONIC) - since < LIMIT

            reported = [ name, since ]
            report(name)
          end
        end
      end

      def report(name)
        lines = [ "", "SLOW TEST (pid #{Process.pid}): #{name} has run for over #{LIMIT}s" ]
        Thread.list.each do |thread|
          next if thread == Thread.current

          lines << "-- thread #{thread.name || thread.object_id} (#{thread.status})"
          lines.concat(Array(thread.backtrace).first(40).map { "   #{_1}" })
        end
        $stderr.puts(lines.join("\n"))
        $stderr.flush
      end
  end

  def before_setup
    SlowTestWatchdog.started("#{self.class.name}##{name}") if SlowTestWatchdog.enabled?
    super
  end

  def after_teardown
    super
  ensure
    SlowTestWatchdog.finished if SlowTestWatchdog.enabled?
  end
end
