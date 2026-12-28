# frozen_string_literal: true

module Ract
  class Context
    # Ends the context at a time: after a timeout, at a deadline, or some time before its parent ends.
    class Deadline < Layer
      attr_reader :cause

      def initialize(timeout: nil, deadline: nil, reserve: nil, cause: nil)
        super()
        raise ArgumentError, 'context: use timeout or deadline, not both' if timeout && deadline
        raise ArgumentError, 'context: a cause needs a time limit' unless timeout || deadline || reserve

        Check.seconds(timeout, 'timeout')
        Check.seconds(reserve, 'reserve')
        Check.time(deadline)
        Check.cause(cause)

        @timeout = timeout
        @deadline = deadline
        @reserve = reserve
        @cause = cause
      end

      def limit(parent)
        left = parent&.remaining

        [@timeout, @deadline && (@deadline - Time.now), @reserve && left && (left - @reserve)].compact.min
      end
    end

    # Carries values, such as a request id.
    class Values < Layer
      attr_reader :values

      def initialize(values)
        super()
        @values = values
      end
    end

    # Interrupts work that knows nothing of contexts, with the same care as Timeout.timeout.
    class Interrupt < Layer
      def around
        @thread = Thread.current
        yield
      end

      def stop
        return if @raised || !@thread

        @raised = true
        # Thread#raise forgets the cause that the error already has
        context.error.then { |error| @thread.raise(error, cause: error.cause) }
      end

      def errors = []
    end

    # Teaches contexts to stop one kind of resource. `drives` makes ctx.using find it.
    #
    #   class PatronDriver < Ract::Context::Driver
    #     drives Patron::Session
    #
    #     def stop = resource.interrupt
    #   end
    class Driver < Layer
      @known = {}.freeze

      class << self
        def drives(type)
          known = Driver.instance_variable_get(:@known).merge(type => self)

          # Shareable, for ctx.using reads it in every Ractor
          Driver.instance_variable_set(:@known, Ractor.make_shareable(known))
        end

        # The closest one: a driver for the class itself wins from one for its parent.
        def for(resource)
          known = Driver.instance_variable_get(:@known)
          type = resource.class.ancestors.find { known.key?(it) }
          raise ArgumentError, "using: no driver for #{resource.class}, pass stop: or write one" unless type

          known[type].new(resource)
        end
      end

      attr_reader :resource

      def initialize(resource)
        super()
        @resource = resource
      end
    end

    # What ctx.using(resource, stop: :close) uses.
    class Stopper < Driver
      def initialize(resource, name)
        super(resource)
        @name = name
      end

      def stop = @name.respond_to?(:call) ? @name.call(resource) : resource.public_send(@name)
    end

    # @api private
    module Check
      module_function

      def seconds(value, name)
        return if value.nil? || (value.is_a?(Numeric) && value.real? && !value.to_f.nan?)

        raise ArgumentError, "context: the #{name} must be a number of seconds, got #{value.inspect}"
      end

      def time(value)
        return if value.nil? || value.is_a?(Time)

        raise ArgumentError, "context: the deadline must be a Time, got #{value.class}"
      end

      def cause(value)
        return if value.nil? || value.is_a?(Exception)

        raise ArgumentError, "context: the cause must be an error, got #{value.class}"
      end
    end

    private_constant :Stopper, :Check
  end
end
