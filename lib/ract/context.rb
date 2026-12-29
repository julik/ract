# frozen_string_literal: true

module Ract
  # Tells many tasks to stop: at a time, or when someone calls cancel. What was made from it stops too.
  class Context
    # The chan that closes when the context ends. Only the context closes it.
    class Done < Chan
      # Keeps the parent in use: without it, a cancel from above would not arrive here.
      def initialize(parent)
        @parent = parent
        super()
      end

      def <<(_value) = raise(Error, 'done: only the context closes this chan')
      def close = raise(Error, 'done: call cancel on the context')
    end

    # How each context ended, as this Ractor knows it. The broker tells it once, so to ask again costs no message.
    class Outcomes
      def self.here = Ractor.store_if_absent(:ract_outcomes) { new }

      def initialize
        @lock = Mutex.new
        @known = ObjectSpace::WeakKeyMap.new
      end

      def of(context)
        @lock.synchronize do
          @known.clear unless @pid == Process.pid
          @pid = Process.pid

          found = @known[context] ||= yield
          found = @known[context] = found.receive(timeout: 0) || found if found.is_a?(Ractor::Port)

          found unless found.is_a?(Ractor::Port)
        end
      end
    end

    # What `on_cancel` returns.
    class Hook
      def initialize(done, work)
        @lock = Mutex.new
        @thread = Thread.new do
          done.receive

          Ract.background(&work).value if claim(:started)
        end
        @thread.report_on_exception = false
      end

      # Returns true if the block will not run. Does not wait for a block that already started.
      def stop = claim(:stopped).tap { |stopped| @thread.kill if stopped }

      # Waits for the end of the block.
      def wait
        @thread.join
        self
      end

      private

      def claim(state)
        @lock.synchronize { @state ? false : (@state = state) && true }
      end
    end

    # How often a layer hears `stop`, and how long its own limit may be ahead of ours, in seconds.
    AGAIN = 0.05
    ENDINGS = [Canceled, DeadlineExceeded].freeze
    private_constant :AGAIN, :ENDINGS

    attr_reader :done

    class << self
      # With a block, cancels the context at the end of the block and returns its value.
      def open(*layers, parent: nil, values: nil, **limits, &work)
        limits = limits.compact
        layers = [*layers, *(Values.new(values) if values), *(Deadline.new(**limits) if limits.any?)]
        other = layers.find { !it.is_a?(Layer) }
        raise ArgumentError, "context: expected a layer, got #{other.class}" if other

        context = new(parent, layers)
        return context.wrapped(layers.select(&:wraps?), &work) if work
        raise ArgumentError, 'context: a layer with around or stop needs a block' if layers.any?(&:wraps?)

        context
      end

      private :new
    end

    def initialize(parent, layers)
      @values = Isolate.copy(layers.map(&:values).reduce(parent&.values || {}, :merge), 'the values')
      @done = Done.new(parent&.done)
      @ends_at, @fake = Broker.report(@done.broker, :make_context, @done.id, parent&.done&.id, *closest(parent, layers))

      freeze
    end

    # A new context that also stops when this one does. Takes the same options as Ract.context.
    def with(*, **, &) = Context.open(*, parent: self, **, &)

    # A new context with the same values, that goes on when this one stops.
    def detach(...) = Context.open(Values.new(@values), ...)

    # Stops it, and what was made from it. Only the first call counts.
    def cancel(cause = nil)
      Check.cause(cause)
      Broker.report(@done.broker, :cancel_context, @done.id, cause)

      self
    end

    def canceled? = !outcome.nil?

    # Raises Ract::Canceled or Ract::DeadlineExceeded when the context ended. The `cause` of the error says why.
    def check
      reason, cause, limit = outcome
      return self unless reason
      raise Canceled, 'context canceled', cause: cause if reason == :canceled

      raise DeadlineExceeded, "context deadline exceeded after #{limit.to_f.round(3)}s", cause: cause
    end

    # The error that `check` raises, or nil.
    def error
      check
      nil
    rescue Canceled, DeadlineExceeded => e
      e
    end

    # Why it ended: what was given to cancel, or else the error.
    def cause = error&.then { it.cause || it }

    def deadline = @ends_at && (Time.now + remaining)

    # Seconds until the deadline, 0 when it passed, nil without one.
    def remaining = @ends_at && [@ends_at - now, 0].max

    def [](key) = @values[key]

    # Like chan.take, chan.receive and chan.each, and `put` for chan <<. These raise when the context ends.
    def take(chan) = receive(chan).first

    def receive(chan)
      check
      found = Ract.select(chan, @done)
      check if found.chan.equal?(@done)

      [found.value, found.ok]
    end

    def each(chan)
      return enum_for(:each, chan) unless block_given?

      while receive(chan) in [value, true]
        yield value
      end

      self
    end

    def put(chan, value)
      check
      check if Ract.select([chan, value], @done).chan.equal?(@done)

      self
    end

    def sleep(seconds)
      check
      check unless Ract.select(@done, after: seconds) == :timeout

      self
    end

    # Runs the block in the background when the context ends.
    def on_cancel(&block)
      raise ArgumentError, 'on_cancel: pass a block' unless block

      Hook.new(@done, block)
    end

    # Runs a block that knows nothing of contexts, such as an HTTP request, and interrupts it when the context ends.
    # Works as Timeout.timeout does, with the same care: the error can come at any line of the block.
    def run(&) = wrap(Interrupt.new, &)

    # Yields the resource, and stops what it does when the context ends. How is up to its Driver, or to `stop:`,
    # the name of a method of the resource or a block that gets the resource.
    def using(resource, stop: nil)
      raise ArgumentError, 'using: pass a block' unless block_given?

      wrap(stop ? Stopper.new(resource, stop) : Driver.for(resource)) { yield resource }
    end

    def inspect = "#<#{self.class} #{@done.id}>"

    # @api private
    def wrapped(layers, &work)
      layers.reverse.reduce(-> { work.call(self) }) { |inner, layer| -> { wrap(layer, &inner) } }.call
    ensure
      cancel
    end

    protected

    attr_reader :values

    private

    # Only the broker knows the time of a clock that a test moves
    def now = @fake ? Broker.ask(@done.broker, :time) : Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # The shortest limit, in seconds, and why.
    def closest(parent, layers)
      limits = layers.filter_map { |layer| layer.limit(parent)&.then { |seconds| [seconds, layer.cause] } }

      limits.min_by(&:first) || [nil, nil]
    end

    def wrap(layer, &)
      check
      layer = layer.on(self)
      value = nil

      # An interrupt waits while the layer sets up and cleans up. It can only hit the work itself
      masked(:never) do
        stopping(layer) { layer.around { value = translating(layer) { masked(:immediate, &) } } }
      end

      value
    end

    # Only for the work: an error in the layer itself is a bug in there, and has to stay visible.
    def translating(layer)
      yield
    rescue *layer.errors => e
      raise if ENDINGS.include?(e.class)

      wait_for_the_end
      check
      raise
    end

    def stopping(layer)
      return yield unless layer.stops?

      left = Queue.new
      hook = on_cancel do
        loop do
          layer.stop
          break if left.pop(timeout: AGAIN)
        end
      end

      begin
        yield
      ensure
        left << true
        hook.wait unless hook.stop
      end
    end

    # A resource that got our limit can be a bit faster than we are. Waits in real time, for a clock that a test holds
    # would never get there.
    def wait_for_the_end
      return unless remaining&.<(AGAIN)

      tries = (AGAIN / 0.001).to_i
      tries.times { canceled? ? break : Kernel.sleep(0.001) }
    end

    # Thread.handle_interrupt passes an argument to its block
    def masked(timing)
      Thread.handle_interrupt(ENDINGS.to_h { [it, timing] }) { |_| yield }
    end

    def outcome
      Outcomes.here.of(self) do
        port = Ractor::Port.new
        ended, = Broker.watch(@done.broker, port, @done.id)

        ended || port
      end
    end
  end
end
