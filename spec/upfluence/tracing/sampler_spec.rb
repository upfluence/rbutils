require 'spec_helper'
require 'support/tracing'

RSpec.describe Upfluence::Tracing::Sampler do
  include TracingHelpers

  def params(trace_id: "01#{'0' * 30}", parent: nil, kind: :internal)
    described_class::Parameters.new(parent_context: parent, trace_id: trace_id, name: 'foo', kind: kind,
                                    attributes: {})
  end

  def trace_id_from_low(low)
    "01#{'0' * 14}#{low.to_s(16).rjust(16, '0')}"
  end

  describe '.ratio' do
    max = (2**64) - 1

    [
      ['one samples everything', 1, max, :record_and_sample],
      ['above one samples everything', 2, max, :record_and_sample],
      ['zero drops everything', 0, 0, :drop],
      ['negative drops everything', -1, 0, :drop],
      ['NaN drops everything', Float::NAN, 0, :drop],
      ['half samples the last value below the threshold', 0.5, 0x7fffffffffffffff, :record_and_sample],
      ['half drops the first value at the threshold', 0.5, 0x8000000000000000, :drop],
      ['half samples the lowest value', 0.5, 0, :record_and_sample],
      ['half drops the highest value', 0.5, max, :drop]
    ].each do |name, fraction, low, decision|
      it name do
        result = described_class.ratio(fraction).should_sample(params(trace_id: trace_id_from_low(low)))

        expect(result).to eq(described_class::Result.new(decision: decision, attributes: {}, trace_state: ''))
      end
    end

    it 'ignores the parent decision' do
      result = described_class.ratio(0.5).should_sample(
        params(trace_id: trace_id_from_low(max), parent: span_context(1, 1, trace_state: 'a=1'))
      )

      expect(result).to eq(described_class::Result.new(decision: :drop, attributes: {}, trace_state: 'a=1'))
    end
  end

  describe '.entry_point' do
    let(:sampler) { described_class.entry_point(described_class::Constant.new(described_class::RECORD_ONLY)) }

    [
      ['delegates the server roots', { kind: :server }, :record_only],
      ['delegates the consumer roots', { kind: :consumer }, :record_only],
      ['drops the client roots', { kind: :client }, :drop],
      ['drops the producer roots', { kind: :producer }, :drop],
      ['drops the internal roots', { kind: :internal }, :drop],
      ['delegates the spans with a parent', { kind: :client, parent: :parent }, :record_only]
    ].each do |name, opts, decision|
      it name do
        opts = opts.merge(parent: span_context(1, 1)) if opts[:parent]

        expect(sampler.should_sample(params(**opts)).decision).to eq(decision)
      end
    end

    it 'takes the kinds of the entry points' do
      sampler = described_class.entry_point(kinds: %w[server producer])

      expect(%i[server producer consumer].map { |k| sampler.should_sample(params(kind: k)).decision }).to eq(
        %i[record_and_sample record_and_sample drop]
      )
    end
  end

  describe '.parent_based' do
    let(:sampler) do
      described_class.parent_based(
        described_class::Constant.new(described_class::RECORD_ONLY),
        local_not_sampled: described_class::ALWAYS_ON
      )
    end

    [
      ['delegates root spans to the root sampler', nil, :record_only],
      ['samples a sampled remote parent', { sampled: true, remote: true }, :record_and_sample],
      ['drops an unsampled remote parent', { sampled: false, remote: true }, :drop],
      ['samples a sampled local parent', { sampled: true }, :record_and_sample],
      ['uses the override for an unsampled local parent', { sampled: false }, :record_and_sample]
    ].each do |name, parent, decision|
      it name do
        parent_context = parent && span_context(1, 1, **parent)

        expect(sampler.should_sample(params(parent: parent_context)).decision).to eq(decision)
      end
    end
  end
end
