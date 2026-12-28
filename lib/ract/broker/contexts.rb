# frozen_string_literal: true

module Ract
  module Broker
    # The contexts of the server. Each one belongs to a chan, its `done`, and has the same id.
    module Contexts
      Context = Struct.new(:id, :parent, :children, :ends_at, :timer, :cause, :watchers, :outcome)

      private

      # Answers with the time when it ends, or nil, and whether a test stopped the clock.
      def make_context(port, id, parent_id, timeout, cause)
        parent = @contexts[parent_id]
        own = timeout && (@clock.now + timeout)
        context = @contexts[id] = Context.new(id, parent, {}, [own, parent&.ends_at].compact.min, nil, cause, [], nil)

        parent&.outcome ? finish_context(context, parent.outcome) : follow(context, own)
        answer(port, [context.ends_at, !@clock.stopped.nil?])
      end

      # The parent already has the timer when it ends first.
      def follow(context, own)
        context.parent.children[context.id] = context if context.parent
        context.timer = @timers.add(own, context) if own && own == context.ends_at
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
    end
  end
end
