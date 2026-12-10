require 'spec_helper'
require 'upfluence/tracing'

RSpec.describe Upfluence::Tracing do
  describe '.tracer' do
    around do |example|
      previous = described_class.instance_variable_get(:@tracer)
      example.run
    ensure
      described_class.tracer = previous
    end

    it 'defaults to the noop tracer' do
      described_class.tracer = nil

      expect(described_class.tracer).to be(Upfluence::Tracing::NOOP_TRACER)
    end

    it 'can be overridden' do
      tracer = Upfluence::Tracing::Tracer.new(collector: Upfluence::Tracing::Collector::NOOP)

      described_class.tracer = tracer

      expect(described_class.tracer).to be(tracer)
    end
  end
end

RSpec.describe Upfluence::Tracing::Attributes do
  describe '.normalize' do
    [
      ['keeps booleans', false, false],
      ['keeps integers', 42, 42],
      ['converts integers overflowing 64 bits', 2**64, '18446744073709551616'],
      ['keeps floats', 1.5, 1.5],
      ['keeps strings', 'foo', 'foo'],
      ['converts symbols', :foo, 'foo'],
      ['uses the message of exceptions', RuntimeError.new('boom'), 'boom'],
      ['converts other values', [1, 2], '[1, 2]']
    ].each do |name, value, want|
      it name do
        expect(described_class.normalize(value)).to eq(want)
      end
    end
  end
end
