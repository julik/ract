# frozen_string_literal: true

module Ract
  module Broker
    # The contexts of the server. Each one belongs to a chan, its `done`, and has the same id.
    module Contexts
      Context = Struct.new(:id, :parent, :children, :timer, :cause, :watchers, :outcome)

      def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      private

      def make_context(port, id, parent_id, deadline, cause)
        parent = @contexts[parent_id]
        context = @contexts[id] = Context.new(id, parent, {}, nil, cause, [], nil)

        if parent&.outcome
          finish_context(context, parent.outcome)
        else
          parent.children[id] = context if parent
          context.timer = @timers.add(deadline, id) if deadline
        end

        answer(port, :ok)
      end

      def cancel_context(port, id, cause)
        finish_context(@contexts[id], [:canceled, cause])
        answer(port, :ok)
      end

      # Answers with how the context ended, or nil. With nil, the port gets one more message at the end.
      def watch(port, id)
        context = @contexts[id]

        context.watchers << port unless context.outcome
        answer(port, [context.outcome])
      end

      def expire
        while (id = @timers.shift(Contexts.now))
          context = @contexts[id]
          finish_context(context, [:deadline, context.cause])
        end
      end

      def finish_context(context, outcome)
        return if context.outcome

        context.outcome = outcome
        leave(context)
        shut(@items[context.id])
        context.watchers.each { |port| answer(port, outcome) }.clear
        context.children.each_value.to_a.each { |child| finish_context(child, outcome) }
      end

      def leave(context)
        @timers.delete(context.timer) if context.timer
        context.parent&.children&.delete(context.id)
      end

      # What has to happen, and when: the closest first.
      class Timers
        def initialize = @list = []

        def add(time, id)
          timer = [time, id]
          @list.insert(position(timer), timer)

          timer
        end

        def delete(timer)
          index = position(timer)

          @list.delete_at(index) if @list[index] == timer
        end

        # Seconds until the next one, or nil.
        def pause(now) = @list.empty? ? nil : [@list.first.first - now, 0].max

        def shift(now)
          @list.shift.last if @list.first && @list.first.first <= now
        end

        private

        def position(timer) = @list.bsearch_index { |other| (other <=> timer) >= 0 } || @list.size
      end
    end
  end
end
