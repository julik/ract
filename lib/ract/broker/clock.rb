# frozen_string_literal: true

module Ract
  module Broker
    # The time of every context, sleep and select. A test can stop it and move it by hand.
    class Clock
      attr_reader :stopped

      def now = @stopped || Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def stop(at = now) = @stopped = at

      def start = @stopped = nil
    end

    # What has to happen, and when: the closest first.
    class Timers
      Timer = Struct.new(:time, :turn, :target)

      def initialize
        @list = []
        @turn = 0
      end

      def add(time, target)
        timer = Timer.new(time, @turn += 1, target)
        @list.insert(position(timer), timer)

        timer
      end

      def delete(timer)
        index = position(timer)

        @list.delete_at(index) if @list[index].equal?(timer)
      end

      def next_time = @list.first&.time

      def shift(now)
        @list.shift if @list.first && @list.first.time <= now
      end

      def count(&) = @list.count(&)

      private

      def position(timer)
        @list.bsearch_index { |other| ([other.time, other.turn] <=> [timer.time, timer.turn]) >= 0 } || @list.size
      end
    end

    # How the server keeps the time.
    module Timekeeping
      # `receive` refuses a timeout too large for a Time, so a far one takes many turns
      LONGEST = 3600 # seconds

      private

      # Seconds until the next timer. A clock that stopped waits for a message.
      def pause
        (@timers.next_time - @clock.now).clamp(0, LONGEST) if @timers.next_time && !@clock.stopped
      end

      def expire(now)
        while (timer = @timers.shift(now))
          case timer.target
          in Server::Request => request then forget(request) && answer(request.port, :timeout)
          in Contexts::Context => context then finish_context(context, [:deadline, context.cause, context.limit])
          end
        end
      end

      # For the tests of an app, see Ract::Testing.
      def stop_clock(port) = answer(port, @clock.stopped ? :stopped : @clock.stop && :ok)

      def start_clock(port) = answer(port, @clock.start || :ok)

      def advance_clock(port, seconds)
        expire(@clock.stop(@clock.now + seconds))
        answer(port, :ok)
      end

      def time(port) = answer(port, @clock.now)

      def sleepers(port) = answer(port, @timers.count { |timer| timer.target.is_a?(Server::Request) })
    end
  end
end
