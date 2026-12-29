# frozen_string_literal: true

module Ract
  # The work started by `go` or by an `async def` method.
  class Task
    def initialize(runner)
      @runner = runner
      @lock = Mutex.new
    end

    # Waits for the work and returns its value, or raises its error.
    # Past the timeout, in seconds, raises Ract::TimeoutError. The work goes on.
    def value(timeout: nil)
      status, result = settled(timeout)

      status == :ok ? result : raise(result)
    end

    # Whether the work ended, with a value or an error. Waits for it up to `within` seconds.
    def finished?(within: 0)
      return true if @result

      !(@runner.is_a?(Ractor) ? wait_ractor(within) : @runner.join(within)).nil?
    end

    def inspect
      "#<#{self.class} #{@runner.is_a?(Ractor) ? 'go' : 'async'}>"
    end

    private

    # A Ractor gives its value only once, so the task keeps it.
    def settled(timeout)
      wait(timeout) if timeout && !@result

      @lock.synchronize { @result ||= @runner.value }
    end

    def wait(timeout)
      raise TimeoutError, "not ready after #{timeout}s" unless finished?(within: timeout)
    end

    def wait_ractor(timeout)
      port = Ractor::Port.new
      @runner.monitor(port)

      port.receive(timeout: timeout)
    ensure
      @runner.unmonitor(port)
      port.close
    end
  end
end
