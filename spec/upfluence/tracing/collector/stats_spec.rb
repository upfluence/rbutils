require 'spec_helper'
require 'support/tracing'

RSpec.describe Upfluence::Tracing::Collector::Stats do
  include TracingHelpers

  let(:stats) { Upfluence::Stats::Collector::Static.new }
  let(:wrapped) { Upfluence::Tracing::Collector::Static.new }
  let(:span) { span_record(name: 'foo', span_context: span_context(1, 1)) }

  let(:scope) { Upfluence::Stats::RootScope.new(stats).scope('app', env: 'test') }

  subject(:collector) { described_class.new(wrapped, scope: scope) }

  it 'counts the spans and forwards them to the collector' do
    2.times { collector.collect(span) }

    expect(wrapped.spans).to eq([span, span])
    expect(stats.snapshot.counters.map(&:to_h)).to eq(
      [{ name: 'tracing_spans_collected_total', labels: {}, value: 2 }]
    )
  end

  it 'logs the errors of the collector with its class' do
    allow(wrapped).to receive(:collect).and_raise(IOError, 'unreachable')
    allow(Upfluence.logger).to receive(:warn)

    collector.collect(span)

    expect(Upfluence.logger).to have_received(:warn).once.with(
      'tracing: Upfluence::Tracing::Collector::Static: IOError: unreachable'
    )
  end

  it 'closes the collector' do
    allow(wrapped).to receive(:close).and_raise(IOError, 'closed')

    expect { collector.close }.to raise_error(IOError, 'closed')
  end
end
