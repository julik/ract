# frozen_string_literal: true

module Ract
  class Context
    # One thing that a context does. Timeouts, values, `run` and resources are all made of these, and so can yours be:
    # override what you need. Each use gets its own copy, so instance variables are safe.
    class Layer
      # The context it works for. There is none yet in `limit`, `cause` and `values`.
      attr_reader :context

      # Seconds until the context has to end, or nil.
      def limit(_parent) = nil

      # The error that says why, when `limit` ended it.
      def cause = nil

      # What to add to the values of the context.
      def values = {}

      # Runs before and after the work. It has to yield, once.
      def around = yield

      # Called from another thread when the context ends, again and again until the work returns.
      def stop = nil

      # What the work raises because of `stop`, or of a limit of its own. It becomes the error of the context.
      def errors = [StandardError]

      # @api private
      def on(context) = dup.tap { it.context = context }

      # @api private
      def stops? = overrides?(:stop)

      # @api private
      def wraps? = stops? || overrides?(:around)

      protected

      attr_writer :context

      private

      def overrides?(name) = method(name).owner != Layer
    end
  end
end
