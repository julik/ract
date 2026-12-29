# frozen_string_literal: true

require 'ract/testing/rspec'

RSpec.describe Ract::Testing do
  def failure
    yield
    nil
  rescue RSpec::Expectations::ExpectationNotMetError => e
    e.message
  end

  describe 'freeze_clock' do
    it 'ends a context only when the time moves' do
      freeze_clock do |clock|
        context = Ract.context(timeout: 3600, cause: IOError.new('slow'))
        clock.advance(3599)
        expect([context.canceled?, context.remaining.round]).to eq([false, 1])

        clock.advance(1)
        expect(context).to have_exceeded_its_deadline.because(IOError)
        expect(context.remaining).to eq(0)
      end
    end

    it 'wakes a sleep, in the main Ractor and in a go' do
      context = Ract.context

      time = seconds do
        freeze_clock do |clock|
          tasks = [Ract.go { context.sleep(60) && :up }, Ract.background { context.sleep(60) && :up }]
          clock.wait_for_sleepers(2).advance(60)

          expect(Ract.all(tasks)).to eq([:up, :up])
        end
      end
      expect(time).to be < 2
    end

    it 'moves step by step through a retry that waits longer each time' do
      tries = Ract.make(:chan, 10)
      context = Ract.context

      freeze_clock do |clock|
        task = Ract.go { [1, 2, 4].each { |wait| (tries << wait) && context.sleep(wait) } }
        [1, 2, 4].each do |wait|
          clock.wait_for_sleepers.advance(wait - 0.5)
          expect(tries.len).to eq(1)
          tries.take
          clock.advance(0.5)
        end
        task.value
      end
    end

    it 'moves the time of a select' do
      ch = Ract.make(:chan)

      freeze_clock do |clock|
        waiter = Thread.new { Ract.select(ch, after: 30) }
        clock.wait_for_sleepers.advance(30)

        expect(waiter.value).to eq(:timeout)
      end
    end

    it 'gives the real time back, even after an error' do
      expect { freeze_clock { raise 'broken' } }.to raise_error('broken')

      context = Ract.context(timeout: 0.02)
      context.done.receive
      expect(context).to have_exceeded_its_deadline
    end

    it 'refuses to freeze twice, or to go back' do
      freeze_clock do |clock|
        expect { freeze_clock { nil } }.to raise_error(Ract::Error, /already frozen/)
        expect { clock.advance(-1) }.to raise_error(ArgumentError, /0 or more/)
        expect(failure { clock.wait_for_sleepers(within: 0.02) }).to eq('expected 1 sleeping after 0.02s, got 0')
      end
    end
  end

  describe 'the end of a context' do
    let(:context) { Ract.context.cancel(IOError.new('gone')) }

    it 'matches the kind and the cause' do
      expect(context).to have_been_canceled
      expect(context).to have_been_canceled.because(IOError)
      expect(Ract.context).not_to have_been_canceled
    end

    it 'says what is wrong' do
      messages = [
        failure { expect(Ract.context).to have_been_canceled },
        failure { expect(context).to have_exceeded_its_deadline },
        failure { expect(context).to have_been_canceled.because(KeyError) },
      ]

      expect(messages).to eq([
                               'expected the context to end with Ract::Canceled, but it goes on',
                               'expected the context to end with Ract::DeadlineExceeded, got Ract::Canceled',
                               'expected the cause to be KeyError, got #<IOError: gone>',
                             ])
    end
  end

  describe 'leak_tasks' do
    it 'accepts what ends, even with an error' do
      expect { Ract.go { Work.fail('broken') } && Ract.background { sleep 0.02 } }.not_to leak_tasks
    end

    it 'names the line of each task that is left' do
      stop = Ract.context
      line = __LINE__ + 2
      message = failure do
        expect { Ract.go { stop.done.receive } && Ract.background { stop.done.receive } }.not_to leak_tasks.within(0.05)
      end
      stop.cancel

      expect(message).to include("#<Ract::Task go> from #{__FILE__}:#{line}", '#<Ract::Task async> from')
    end

    it 'counts a go inside another go' do
      stop = Ract.context
      message = failure do
        expect { Ract.go { Ract.go { stop.done.receive } && 1 }.value }.not_to leak_tasks.within(0.05)
      end
      stop.cancel

      expect(message).to include('a go inside another go')
    end
  end

  describe 'take_within' do
    it 'gives the value, or fails instead of waiting forever' do
      ch = Ract.make(:chan, 1)
      ch << nil

      expect(take_within(ch)).to be_nil
      expect(failure { take_within(ch, 0.02) }).to match(/expected a value from .* got nothing after 0.02s/)
      expect(failure { take_within(ch.close) }).to match(/but it is closed/)
    end
  end

  it 'works in Minitest, and fails as an assertion' do
    output = Script.run(<<~RUBY)
      require 'minitest/autorun'
      require 'ract/testing/minitest'

      class ContextTest < Minitest::Test
        def test_passes
          freeze_clock do |clock|
            context = Ract.context(timeout: 60)
            clock.advance(60)
            assert_deadline_exceeded context
          end
          assert_canceled Ract.context.cancel(IOError.new), cause: IOError
          assert_no_leaks { Ract.go { 1 } }
          assert_equal 1, take_within(Ract.make(:chan, 1) << 1)
        end

        def test_fails = assert_canceled(Ract.context)

        def test_leaks
          stop = Ract.context
          assert_no_leaks(within: 0.05) { Ract.go { stop.done.receive } }
        ensure
          stop.cancel
        end
      end
    RUBY

    expect(output).to include('3 runs, 7 assertions, 2 failures, 0 errors', 'but it goes on',
                              '#<Ract::Task go> from -e:20')
  end

  it 'is not there without its own require' do
    expect(Script.run('p defined?(Ract::Testing)')).to eq("nil\n")
  end

  describe 'layers with a frozen clock' do
    # Works for five real seconds, unless someone aborts it
    thing = Class.new do
      attr_reader :started

      def initialize = (@started = Queue.new) && @stop = Queue.new
      def abort = @stop << true
      def work = (@started << true) && @stop.pop(timeout: 5) ? raise(IOError, 'aborted') : :done
    end

    it 'stops a resource when the time comes' do
      used = thing.new

      freeze_clock do |clock|
        context = Ract.context(timeout: 3600)
        Thread.new { used.started.pop && clock.advance(3600) }

        expect { context.using(used, stop: :abort, &:work) }
          .to raise_error(Ract::DeadlineExceeded, 'context deadline exceeded after 3600.0s')
      end
    end

    it 'interrupts a block when the time comes' do
      freeze_clock do |clock|
        started = Queue.new
        Thread.new { started.pop && clock.advance(60) }

        expect { Ract.context(timeout: 60) { |ctx| ctx.run { (started << true) && sleep(5) } } }
          .to raise_error(Ract::DeadlineExceeded)
      end
    end

    it 'keeps a reserve of the time that the test moves' do
      freeze_clock do |clock|
        Ract.context(timeout: 60) do |ctx|
          clock.advance(20)
          work = ctx.with(reserve: 10)
          expect([ctx.remaining, work.remaining]).to eq([40, 30])

          clock.advance(30)
          expect(work).to have_exceeded_its_deadline
          expect([ctx.canceled?, ctx.remaining]).to eq([false, 10])
        end
      end
    end

    it 'does not wait forever for a resource that failed just before the end' do
      freeze_clock do
        Ract.context(timeout: 0.01) do |ctx|
          expect { ctx.using(thing.new, stop: :abort) { raise IOError, 'mine' } }.to raise_error(IOError, 'mine')
        end
      end
    end

    it 'leaves no task behind' do
      expect { Ract.context(timeout: 0.01) { |ctx| ctx.using(thing.new, stop: :abort, &:work) } rescue Ract::Error }
        .not_to leak_tasks
    end
  end
end
