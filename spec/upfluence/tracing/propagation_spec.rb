require 'spec_helper'
require 'support/tracing'

RSpec.describe Upfluence::Tracing::Propagation do
  include TracingHelpers

  let(:empty) { Upfluence::Tracing::Context::EMPTY }
  let(:baggage) { Upfluence::Tracing::Baggage::EMPTY.set('tenant', 'acme') }

  describe described_class::TraceContext do
    let(:propagator) { described_class.new }

    describe '#inject' do
      it 'writes the traceparent and the tracestate' do
        carrier = {}
        context = empty.with_span(Upfluence::Tracing::NonRecordingSpan.new(span_context(10, 11, trace_state: 'a=1')))

        propagator.inject(carrier, context: context)

        expect(carrier).to eq(
          'traceparent' => '00-0000000000000000000000000000000a-000000000000000b-01',
          'tracestate'  => 'a=1'
        )
      end

      it 'writes nothing without a valid span context' do
        carrier = {}

        propagator.inject(carrier, context: empty)

        expect(carrier).to be_empty
      end

      it 'reads the current context by default' do
        carrier = {}

        Upfluence::Tracing.with_span(Upfluence::Tracing::NonRecordingSpan.new(span_context(1, 2, sampled: false))) do
          propagator.inject(carrier)
        end

        expect(carrier).to eq('traceparent' => '00-00000000000000000000000000000001-0000000000000002-00')
      end
    end

    describe '#extract' do
      valid = '00-0000000000000000000000000000000a-000000000000000b-01'

      it 'reads the remote span context and the trace state' do
        context = propagator.extract({ 'traceparent' => valid, 'tracestate' => 'a=1, b=2' }, context: empty)

        expect(context.span_context).to eq(span_context(10, 11, trace_state: 'a=1,b=2', remote: true))
      end

      it 'ignores an invalid trace state' do
        context = propagator.extract({ 'traceparent' => valid, 'tracestate' => 'A=1' }, context: empty)

        expect(context.span_context).to eq(span_context(10, 11, remote: true))
      end

      it 'accepts the future versions' do
        header  = 'cc-0000000000000000000000000000000a-000000000000000b-09-what-the-future-holds'
        context = propagator.extract({ 'traceparent' => header }, context: empty)

        expect(context.span_context).to eq(span_context(10, 11, trace_flags: 9, remote: true))
      end

      [
        ['missing', nil],
        ['too short', '00-0000000000000000000000000000000a-000000000000000b-0'],
        ['version 00 with a suffix', "#{valid}-extra"],
        ['version ff', 'ff-0000000000000000000000000000000a-000000000000000b-01'],
        ['uppercase', '00-0000000000000000000000000000000A-000000000000000b-01'],
        ['zero trace ID', "00-#{'0' * 32}-000000000000000b-01"],
        ['zero span ID', "00-0000000000000000000000000000000a-#{'0' * 16}-01"],
        ['future version without separator', 'cc-0000000000000000000000000000000a-000000000000000b-01x']
      ].each do |name, header|
        it "ignores a #{name} traceparent" do
          expect(propagator.extract({ 'traceparent' => header }, context: empty)).to be(empty)
        end
      end
    end
  end

  describe described_class::Baggage do
    let(:propagator) { described_class.new }

    it 'writes the baggage' do
      carrier = {}

      propagator.inject(carrier, context: empty.with_baggage(baggage))

      expect(carrier).to eq('baggage' => 'tenant=acme')
    end

    it 'reads the baggage' do
      expect(propagator.extract({ 'baggage' => 'tenant=acme' }, context: empty).baggage).to eq(baggage)
    end

    it 'ignores a missing or invalid baggage' do
      expect(propagator.extract({}, context: empty)).to be(empty)
      expect(propagator.extract({ 'baggage' => 'tenant' }, context: empty)).to be(empty)
      expect(propagator.extract({ 'baggage' => ';' }, context: empty)).to be(empty)
    end
  end

  describe 'DEFAULT' do
    it 'propagates the span context and the baggage' do
      carrier = {}
      context = empty.with_span(Upfluence::Tracing::NonRecordingSpan.new(span_context(10, 11))).with_baggage(baggage)

      described_class::DEFAULT.inject(carrier, context: context)

      extracted = described_class::DEFAULT.extract(carrier, context: empty)

      expect(carrier.keys).to eq(%w[traceparent baggage])
      expect([extracted.span_context, extracted.baggage]).to eq([span_context(10, 11, remote: true), baggage])
    end
  end

  describe described_class::RackEnvCarrier do
    it 'maps the header names to the rack env' do
      env     = { 'HTTP_TRACEPARENT' => 'foo' }
      carrier = described_class.new(env)

      carrier['x-request-id'] = 'bar'

      expect(carrier['traceparent']).to eq('foo')
      expect(env).to eq('HTTP_TRACEPARENT' => 'foo', 'HTTP_X_REQUEST_ID' => 'bar')
    end
  end
end
