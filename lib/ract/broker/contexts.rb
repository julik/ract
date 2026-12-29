# frozen_string_literal: true

module Ract
  module Broker
    # The contexts of the server. Each one belongs to a chan, its `done`, and has the same id.
    module Contexts
      Context = Struct.new(:id, :parent, :children, :ends_at, :timer, :limit, :cause, :watchers, :outcome)

      private

      # Answers with the time when it ends, or nil, and whether a test stopped the clock.
      def make_context(port, id, parent_id, limit = nil, cause = nil)
        parent = @contexts[parent_id]
        own = limit && (@clock.now + limit)
        ends_at = [own, parent&.ends_at].compact.min
        context = @contexts[id] = Context.new(id, parent, {}, ends_at, nil, limit, cause, [], nil)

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

      # Everyone hears why before any `done` closes: who wakes up from `done` asks for the reason at once.
      def finish_context(context, outcome)
        return if context.outcome

        leave(context)
        ended = family(context).each { |member| member.outcome = outcome }

        ended.flat_map(&:watchers).each { |port| answer(port, outcome) }
        ended.each { |member| retire(member) }
      end

      def retire(context)
        @timers.delete(context.timer) if context.timer
        context.children.clear
        context.watchers.clear
        shut(@items[context.id])
      end

      # The context and all that was made from it. Not recursive, for a very deep one would end the broker.
      def family(context)
        found = [context]
        found.each { |member| found.concat(member.children.values) }
      end

      def leave(context)
        @timers.delete(context.timer) if context.timer
        context.parent&.children&.delete(context.id)
      end
    end
  end
end
