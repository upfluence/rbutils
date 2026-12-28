require 'spec_helper'
require 'stringio'
require 'support/tracing'

RSpec.describe Upfluence::Tracing::Collector do
  include TracingHelpers

  describe '.multi' do
    let(:a) { described_class::Static.new }
    let(:b) { described_class::Static.new }

    it 'returns the noop collector or the single collector as is' do
      expect(described_class.multi).to be(described_class::NOOP)
      expect(described_class.multi(a)).to be(a)
    end

    it 'forwards the spans to every collector and closes them all' do
      failing = described_class::Noop.new
      closed  = []

      allow(failing).to receive(:close).and_raise(IOError, 'closed')
      allow(a).to receive(:close) { closed << :a }
      allow(b).to receive(:close) { closed << :b }

      multi = described_class.multi(a, failing, b)
      span  = span_record(name: 'foo', span_context: span_context(1, 1))

      multi.collect(span)

      expect([a.spans, b.spans]).to eq([[span], [span]])
      expect { multi.close }.to raise_error(IOError, 'closed')
      expect(closed).to eq(%i[a b])
    end

    it 'logs the errors of a collector and forwards the span to the others' do
      failing = described_class::Noop.new
      span    = span_record(name: 'foo', span_context: span_context(1, 1))

      allow(failing).to receive(:collect).and_raise(IOError, 'unreachable')
      allow(Upfluence.logger).to receive(:warn)

      described_class.multi(a, failing, b).collect(span)

      expect([a.spans, b.spans]).to eq([[span], [span]])
      expect(Upfluence.logger).to have_received(:warn).once.with(
        'tracing: Upfluence::Tracing::Collector::Noop: IOError: unreachable'
      )
    end
  end

  describe described_class::Static do
    it 'sorts the spans by start time, name and span ID' do
      early  = span_record(name: 'z', span_context: span_context(1, 9), start_time: TracingHelpers::T0 - 1)
      late_a = span_record(name: 'a', span_context: span_context(1, 3))
      late_b = span_record(name: 'b', span_context: span_context(1, 2))
      late_c = span_record(name: 'b', span_context: span_context(1, 1))

      [late_b, late_a, late_c, early].each { |s| subject.collect(s) }

      expect(subject.spans).to eq([early, late_a, late_c, late_b])

      subject.reset

      expect(subject.spans).to be_empty
    end
  end

  describe described_class::Log do
    let(:output) { StringIO.new }
    let(:logger) { Logger.new(output, formatter: ->(severity, _time, _progname, msg) { "#{severity} #{msg}\n" }) }

    it 'logs the span at the debug level by default' do
      described_class.new(logger: logger).collect(
        span_record(
          name:         'fetch orders',
          kind:         :client,
          span_context: span_context(1, 2),
          parent:       span_context(1, 1),
          end_time:     TracingHelpers::T0 + 0.25,
          attributes:   { 'orders.count' => 2, 'provider' => 'shopify inc' },
          status:       Upfluence::Tracing::Record::Status.new(code: :error, description: 'timeout'),
          scope:        'shopify'
        )
      )

      expect(output.string).to eq(
        'DEBUG span "fetch orders" finished tracing.name="fetch orders" ' \
        'tracing.trace_id=00000000000000000000000000000001 tracing.span_id=0000000000000002 ' \
        'tracing.parent_span_id=0000000000000001 tracing.kind=client tracing.status=error ' \
        'tracing.status_description=timeout tracing.duration=0.250000s tracing.scope=shopify ' \
        "tracing.attributes.orders.count=2 tracing.attributes.provider=\"shopify inc\"\n"
      )
    end

    it 'omits the empty fields and logs at the given level' do
      logger.level = Logger::INFO

      described_class.new(logger: logger, level: :info).collect(
        span_record(name: 'foo', span_context: span_context(1, 1))
      )

      expect(output.string).to eq(
        'INFO span "foo" finished tracing.name=foo tracing.trace_id=00000000000000000000000000000001 ' \
        "tracing.span_id=0000000000000001 tracing.kind=internal tracing.status=unset tracing.duration=0.000000s\n"
      )
    end
  end
end
