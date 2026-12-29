# frozen_string_literal: true

RSpec.describe Ract::Context::Layer do
  # Works until someone aborts it. Like curl, it forgets an abort that comes before the work starts.
  resource = Class.new do
    attr_accessor :limit
    attr_reader :aborts

    def initialize = @aborts = 0
    def abort = (@aborts += 1) && @queue&.push(true)

    def work(seconds = 5)
      @queue = Queue.new
      raise IOError, 'aborted' if @queue.pop(timeout: [limit, seconds].compact.min)

      limit && limit < seconds ? raise(IOError, 'too slow') : :done
    end
  end

  let(:thing) { resource.new }
  let(:root) { Ract.context }

  def cancel_soon(context, after = 0.05) = Thread.new { sleep(after) && context.cancel(ArgumentError.new('left')) }

  describe 'a class of your own' do
    it 'goes around the work, the first one outside' do
      seen = []
      log = Class.new(described_class) do
        define_method(:initialize) { |name| @name = name }
        define_method(:around) do |&work|
          seen << "#{@name} in"
          work.call
        ensure
          seen << "#{@name} out"
        end
      end

      expect(root.with(log.new('a'), log.new('b')) { |ctx| (seen << ctx.class) && 7 }).to eq(7)
      expect(seen).to eq(['a in', 'b in', Ract::Context, 'b out', 'a out'])
    end

    it 'can set a limit, say why, and carry values' do
      polite = Class.new(described_class) do
        def limit(_parent) = 0.05
        def cause = IOError.new('polite')
        def values = { polite: true }
      end
      context = Ract.context(polite.new, timeout: 5, values: { user: 1 })

      expect([context[:polite], context[:user]]).to eq([true, 1])
      expect { context.sleep(5) }.to raise_error(Ract::DeadlineExceeded, 'context deadline exceeded after 0.05s')
      expect(context.cause).to be_a(IOError)
    end

    it 'can be used twice at once' do
      layer = Class.new(described_class) do
        def around
          @mine = Thread.current
          sleep 0.02
          @mine == Thread.current ? yield : raise('shared')
        end
      end.new

      expect(4.times.map { Thread.new { root.with(layer) { :ok } } }.map(&:value)).to all(eq(:ok))
    end

    it 'needs a block for what goes around it' do
      stopper = Class.new(described_class) { def stop = nil }

      expect { root.with(stopper.new) }.to raise_error(ArgumentError, /needs a block/)
      expect { root.with(5) }.to raise_error(ArgumentError, 'context: expected a layer, got Integer')
    end
  end

  describe 'the built-in ones' do
    it 'are what the options make' do
      slow = IOError.new('slow')
      layers = [Ract::Context::Values.new({ a: 1 }), Ract::Context::Deadline.new(timeout: 0.03, cause: slow)]
      context = Ract.context(*layers)

      expect(context[:a]).to eq(1)
      expect { context.sleep(5) }.to raise_error(Ract::DeadlineExceeded) { expect(it.cause).to be_a(IOError) }
    end

    it 'keep some time for the parent' do
      Ract.context(timeout: 0.3) do |ctx|
        expect { ctx.with(reserve: 0.2) { |work| work.sleep(5) } }.to raise_error(Ract::DeadlineExceeded)
        expect(ctx.remaining).to be_between(0.1, 0.2)
        expect(ctx.canceled?).to be(false)
      end
    end

    it 'have nothing to keep from a parent without a limit' do
      expect(root.with(reserve: 1).remaining).to be_nil
      expect(root.with(reserve: 1, timeout: 9).remaining).to be_within(0.1).of(9)
    end

    it 'say how long the limit was that ended it' do
      Ract.context(timeout: 0.04) do |ctx|
        expect { ctx.with(timeout: 9).sleep(5) }.to raise_error(/after 0.04s/)
      end
    end

    it 'add values to the ones that detach keeps' do
      audit = Ract.context(values: { a: 1, b: 1 }).detach(values: { b: 2 })

      expect([audit[:a], audit[:b]]).to eq([1, 2])
    end
  end

  describe 'using' do
    it 'yields the resource and gives the value of the block' do
      expect(root.using(thing, stop: :abort) { it.work(0) }).to eq(:done)
      expect(thing.aborts).to eq(0)
    end

    it 'stops it when the context ends, for any reason' do
      cancel_soon(root)

      expect { root.using(thing, stop: :abort, &:work) }
        .to raise_error(Ract::Canceled) { expect(it.cause.message).to eq('left') }
      expect { Ract.context(timeout: 0.05) { |ctx| ctx.using(thing, stop: lambda(&:abort), &:work) } }
        .to raise_error(Ract::DeadlineExceeded)
      expect(thing.work(0)).to eq(:done)
    end

    it 'stops it at once' do
      took = 5.times.map do
        seconds { Ract.context(timeout: 0.02) { |ctx| ctx.using(thing, stop: :abort, &:work) } rescue Ract::Error }
      end

      expect(took.min).to be_between(0.02, 0.05)
    end

    it 'stops again when the work was not there yet' do
      cancel_soon(root, 0)
      used = proc { sleep(0.1) && it.work }

      expect { root.using(thing, stop: :abort, &used) }.to raise_error(Ract::Canceled)
      expect(thing.aborts).to be > 1
    end

    it 'never stops after the block' do
      100.times do
        Ract.context(timeout: 0.002) { |ctx| ctx.using(thing, stop: :abort) { it.work(rand * 0.004) } } rescue Ract::Error
        before = thing.aborts

        expect([thing.work(0.001), thing.aborts]).to eq([:done, before])
      end
    end

    it 'keeps the errors that are not about the end' do
      expect { root.using(thing, stop: :abort) { raise KeyError, 'mine' } }.to raise_error(KeyError, 'mine')
    end

    it 'refuses what it has no driver for, and a missing block' do
      expect { root.using(5) { nil } }.to raise_error(ArgumentError, /no driver for Integer/)
      expect { root.using(thing, stop: :abort) }.to raise_error(ArgumentError, 'using: pass a block')
    end
  end

  describe Ract::Context::Driver do
    around do |example|
      known = described_class.instance_variable_get(:@known)
      example.run
    ensure
      described_class.instance_variable_set(:@known, known)
    end

    before do
      stub_const('Thing', resource)
      stub_const('ThingDriver', Class.new(described_class) do
        drives Thing

        def around
          before = resource.limit
          resource.limit = [before, context.remaining].compact.min
          yield
        ensure
          resource.limit = before
        end

        def stop = resource.abort
        def errors = [IOError]
      end)
    end

    it 'is found by the class of the resource, or of its parent' do
      cancel_soon(root)

      expect { root.using(Class.new(Thing).new, &:work) }.to raise_error(Ract::Canceled)
    end

    it 'prefers the closest class' do
      special = Class.new(Thing)
      closer = Class.new(described_class) { drives special }

      expect(described_class.for(special.new)).to be_a(closer)
      expect(described_class.for(Thing.new)).to be_a(ThingDriver)
    end

    it 'gives a limit, and puts it back' do
      thing.limit = 3
      expect(Ract.context(timeout: 1) { |ctx| ctx.using(thing, &:limit) }).to be < 1
      expect(thing.limit).to eq(3)
    end

    it 'gives the error of the context when the resource was a bit faster' do
      50.times do
        expect { Ract.context(timeout: 0.004) { |ctx| ctx.using(thing, &:work) } }.to raise_error(Ract::DeadlineExceeded)
      end
    end

    it 'translates only the errors it names' do
      failing = proc { root.cancel && raise(KeyError, 'mine') }

      expect { root.using(thing, &failing) }.to raise_error(KeyError, 'mine')
    end

    it 'cleans up in peace when run interrupts around it' do
      late = Class.new(described_class) do
        def around
          yield
        ensure
          sleep 0.05
          resource.limit = :cleaned
        end
      end
      stub_const('Late', Class.new(Thing)) && late.drives(Late)
      used = Late.new

      expect { Ract.context(timeout: 0.03) { |ctx| ctx.run { ctx.using(used) { sleep 5 } } } }
        .to raise_error(Ract::DeadlineExceeded)
      expect(used.limit).to eq(:cleaned)
    end

    it 'shows a bug in the driver, also when the context ended' do
      broken = Class.new(described_class) do
        def around
          yield
        ensure
          resource.no_such_thing
        end
      end
      broken.drives(stub_const('Odd', Class.new(Thing)))

      expect { Ract.context(timeout: 0.02) { |ctx| ctx.using(Odd.new) { ctx.sleep(5) } } }.to raise_error(NoMethodError)
    end

    it 'works inside go' do
      task = Ract.go { Ract.context(timeout: 0.05) { |ctx| ctx.using(Thing.new, &:work) } }

      expect { task.value }.to raise_error(Ract::DeadlineExceeded)
    end
  end
end
