# frozen_string_literal: true

require 'rspec/core'
require 'rspec/expectations'
require 'ract/testing'

RSpec.configure { |config| config.include(Ract::Testing) }

{ have_been_canceled: Ract::Canceled, have_exceeded_its_deadline: Ract::DeadlineExceeded }.each do |name, error|
  # expect(ctx).to have_been_canceled.because(UserLeft)
  RSpec::Matchers.define(name) do
    match { |context| (@message = Ract::Testing.mismatch(context, error, @cause)).nil? }
    chain(:because) { |cause| @cause = cause }
    failure_message { @message }
  end
end

# expect { report.run }.not_to leak_tasks
RSpec::Matchers.define(:leak_tasks) do
  supports_block_expectations

  match { |block| (@left = Ract::Testing.leaks(within: @within || 1, &block)).any? }
  chain(:within) { |seconds| @within = seconds }
  failure_message { 'expected a task to be left' }
  failure_message_when_negated { "expected no task left, got:\n  #{@left.join("\n  ")}" }
end
