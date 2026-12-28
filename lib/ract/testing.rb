# frozen_string_literal: true

require 'ract'
require 'timeout'

module Ract
  # Helpers for the tests of an app, the same ones in RSpec and in Minitest:
  #
  #   require 'ract/testing/rspec'    # or 'ract/testing/minitest'
  module Testing
    # The time of contexts, `ctx.sleep` and `Ract.select(after:)`, while a test holds it.
    class Clock
      def initialize(test, broker)
        @test = test
        @broker = broker
      end

      # Moves the time, and wakes at once everyone whose time came.
      def advance(seconds)
        raise ArgumentError, "advance: expected 0 or more seconds, got #{seconds}" if seconds.negative?

        Broker.ask(@broker, :advance_clock, seconds)
        self
      end

      # Waits until this many tasks sleep. Without it, `advance` can run before the task starts to sleep.
      def wait_for_sleepers(count = 1, within: 5)
        found = Testing.poll(within) { (Broker.ask(@broker, :sleepers) >= count) || nil }
        asleep = found ? count : Broker.ask(@broker, :sleepers)

        Testing.verify(@test, found, "expected #{count} sleeping after #{within}s, got #{asleep}")
        self
      end
    end

    # Remembers what the main Ractor started, to name what is left.
    module Tracking
      def spawn(...) = Testing.track(super)
      def background(...) = Testing.track(super)
    end

    LIB = File.expand_path('..', __dir__)
    private_constant :LIB

    @tasks = nil

    class << self
      def track(task)
        @tasks << [task, caller_locations.find { !it.path.start_with?(LIB) }] if Ractor.main? && @tasks

        task
      end

      # What the block started and did not end, as text.
      def leaks(within: 1)
        Broker.current
        before = Ractor.count
        outer = @tasks
        started = @tasks = []
        yield

        remaining(started, before, within)
      ensure
        @tasks = outer
      end

      # Says why the context did not end this way, or nil when it did.
      def mismatch(context, error, cause)
        found = context.error
        return "expected the context to end with #{error}, but it goes on" unless found
        return "expected the context to end with #{error}, got #{found.class}" unless found.is_a?(error)
        return if cause.nil? || cause === found.cause # rubocop:disable Style/CaseEquality

        "expected the cause to be #{cause.inspect}, got #{found.cause.inspect}"
      end

      # Fails the test in the way of its framework.
      def verify(test, passed, message)
        if defined?(::RSpec::Core::ExampleGroup) && test.is_a?(::RSpec::Core::ExampleGroup)
          ::RSpec::Expectations.fail_with(message) unless passed
        elsif test.respond_to?(:assert, true)
          test.__send__(:assert, passed, message)
        elsif !passed
          raise Error, message
        end
      end

      # Always in real time.
      def poll(within)
        finish = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within

        until (found = yield)
          return if Process.clock_gettime(Process::CLOCK_MONOTONIC) > finish

          sleep(0.001)
        end

        found
      end

      private

      def remaining(started, before, within)
        poll(within) { started.all? { |task, _| task.finished? } && Ractor.count <= before }

        named = started.reject { |task, _| task.finished? }
        names = named.map { |task, line| "#{task.inspect} from #{line&.path}:#{line&.lineno}" }

        names + Array.new(nested(named, before)) { 'a go inside another go' }
      end

      # Only the main Ractor can write in our list, so the others are just counted.
      def nested(named, before)
        [Ractor.count - before - named.count { |task, _| task.inspect.include?(' go>') }, 0].max
      end
    end

    Ract.singleton_class.prepend(Tracking)

    # Stops the time of Ract for the block. The rest of Ruby, `task.value(timeout:)` included, keeps the real one.
    # The clock belongs to the whole process: do not use it in tests that run in parallel threads.
    def freeze_clock
      broker = Broker.current
      raise Error, 'freeze_clock: the clock is already frozen' if Broker.ask(broker, :stop_clock) == :stopped

      begin
        yield Clock.new(self, broker)
      ensure
        Broker.ask(broker, :start_clock)
      end
    end

    # Takes from the chan, and fails the test when nothing comes. In real time, even with a frozen clock.
    def take_within(chan, seconds = 1)
      value, open = Timeout.timeout(seconds) { chan.receive }
      Testing.verify(self, open, "expected a value from #{chan.inspect}, but it is closed")

      value
    rescue Timeout::Error
      Testing.verify(self, false, "expected a value from #{chan.inspect}, got nothing after #{seconds}s")
    end

    def assert_canceled(context, cause: nil)
      message = Testing.mismatch(context, Canceled, cause)
      Testing.verify(self, message.nil?, message)
    end

    def assert_deadline_exceeded(context, cause: nil)
      message = Testing.mismatch(context, DeadlineExceeded, cause)
      Testing.verify(self, message.nil?, message)
    end

    # Fails when a task that started in the block still runs, `within` seconds after its end.
    def assert_no_leaks(within: 1, &)
      left = Testing.leaks(within:, &)
      Testing.verify(self, left.empty?, "expected no task left, got:\n  #{left.join("\n  ")}")
    end
  end
end
