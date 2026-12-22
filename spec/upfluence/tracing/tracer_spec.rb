require 'spec_helper'
require 'support/tracing'

RSpec.describe Upfluence::Tracing::Tracer do
  include TracingHelpers

  let(:tracer) { build_tracer(resource: { 'service.name' => 'rbutils' }) }

  describe '#in_span' do
    it 'records a root span and returns the block value' do
      result = tracer.in_span('fetch', kind: :client, attributes: { 'orders.count' => 2 }) do |span|
        tracing_clock.advance(1.5)
        span.set_attributes('orders.status' => 'paid')

        :done
      end

      expect(result).to eq(:done)
      expect(tracing_collector.spans).to eq(
        [
          span_record(
            name:         'fetch',
            kind:         :client,
            span_context: span_context(1, 1),
            end_time:     TracingHelpers::T0 + 1.5,
            attributes:   { 'orders.count' => 2, 'orders.status' => 'paid' },
            resource:     { 'service.name' => 'rbutils' }
          )
        ]
      )
    end

    it 'makes the span the parent of the spans started in the block' do
      tracer.in_span('parent') do |parent|
        expect(Upfluence::Tracing.current_span).to be(parent)

        tracer.in_span('child') { nil }
      end

      expect(Upfluence::Tracing.current_span).to be(Upfluence::Tracing::NOOP_SPAN)
      expect(tracing_collector.spans).to eq(
        [
          span_record(name: 'child', span_context: span_context(1, 2), parent: span_context(1, 1),
                      resource: { 'service.name' => 'rbutils' }),
          span_record(name: 'parent', span_context: span_context(1, 1),
                      resource: { 'service.name' => 'rbutils' })
        ]
      )
    end

    it 'records the exception raised by the block and raises it again' do
      expect { tracer.in_span('fail') { raise ArgumentError, 'boom' } }.to raise_error(ArgumentError, 'boom')

      expect(tracing_collector.spans).to eq(
        [
          span_record(
            name:         'fail',
            span_context: span_context(1, 1),
            events:       [
              Upfluence::Tracing::Record::Event.new(
                name:       'exception',
                time:       TracingHelpers::T0,
                attributes: { 'exception.message' => 'boom', 'exception.type' => 'ArgumentError' }
              )
            ],
            status:       Upfluence::Tracing::Record::Status.new(code: :error, description: 'boom'),
            resource:     { 'service.name' => 'rbutils' }
          )
        ]
      )
    end

    it 'logs the errors of the collector without altering the outcome of the block' do
      allow(tracing_collector).to receive(:collect).and_raise(IOError, 'unreachable')
      allow(Upfluence.logger).to receive(:warn)

      expect(tracer.in_span('ok') { :done }).to eq(:done)
      expect { tracer.in_span('fail') { raise ArgumentError, 'boom' } }.to raise_error(ArgumentError, 'boom')

      expect(Upfluence.logger).to have_received(:warn).twice.with(
        'tracing: Upfluence::Tracing::Collector::Static: IOError: unreachable'
      )
    end
  end

  describe '#start_span' do
    it 'starts a new trace when new_root is set' do
      tracer.in_span('parent') do
        tracer.start_span('root', new_root: true).finish
      end

      expect(tracing_collector.spans.map { |s| [s.name, s.span_context, s.parent] }).to eq(
        [['parent', span_context(1, 1), nil], ['root', span_context(2, 2), nil]]
      )
    end

    it 'continues the trace of a remote parent, keeping its trace state' do
      remote = span_context(10, 11, trace_state: 'a=1', remote: true)
      context = Upfluence::Tracing.current_context.with_remote_span_context(remote)

      Upfluence::Tracing.with_context(context) { tracer.start_span('child').finish }

      expect(tracing_collector.spans.map { |s| [s.span_context, s.parent] }).to eq(
        [[span_context(10, 1, trace_state: 'a=1'), remote]]
      )
    end

    it 'records the links' do
      link = Upfluence::Tracing::Record::Link.new(span_context: span_context(7, 7), attributes: { kind: :batch })

      tracer.start_span('consume', kind: :consumer, links: [link]).finish

      expect(tracing_collector.spans.first.links).to eq(
        [Upfluence::Tracing::Record::Link.new(span_context: span_context(7, 7), attributes: { 'kind' => 'batch' })]
      )
    end

    it 'starts non recording spans within Tracing.suppress' do
      tracer.in_span('parent') do |parent|
        Upfluence::Tracing.suppress do
          tracer.in_span('suppressed') do |span|
            expect(span.recording?).to be(false)
            expect(span.context).to eq(parent.context)
          end

          expect(Upfluence::Tracing.current_context.with_span(parent).suppressed?).to be(true)
        end

        expect(Upfluence::Tracing.current_context.suppressed?).to be(false)
      end

      expect(tracing_collector.spans.map(&:name)).to eq(['parent'])
    end

    it 'rejects unknown kinds' do
      expect { tracer.start_span('foo', kind: :unknown) }.to raise_error(ArgumentError)
    end

    context 'when the sampler drops the span' do
      let(:tracer) { build_tracer(sampler: Upfluence::Tracing::Sampler::ALWAYS_OFF) }

      it 'returns a non recording span carrying an unsampled span context' do
        span = tracer.start_span('dropped')

        span.finish

        expect(span.recording?).to be(false)
        expect(span.context).to eq(span_context(1, 1, sampled: false))
        expect(tracing_collector.spans).to be_empty
      end
    end

    context 'when the sampler records without sampling' do
      let(:tracer) do
        build_tracer(sampler: Upfluence::Tracing::Sampler::Constant.new(Upfluence::Tracing::Sampler::RECORD_ONLY))
      end

      it 'records the span without the sampled flag' do
        tracer.start_span('recorded').finish

        expect(tracing_collector.spans.map(&:span_context)).to eq([span_context(1, 1, sampled: false)])
      end
    end

    context 'with the default sampler' do
      let(:tracer) { build_tracer(sampler: described_class::DEFAULT_SAMPLER) }

      it 'only starts a trace at the entry points, and drops the children of the other roots' do
        tracer.in_span('GET /orders', kind: :server) { tracer.in_span('Order Load', kind: :client) { nil } }
        tracer.in_span('consume', kind: :consumer) { nil }

        orphan = tracer.in_span('POST', kind: :client) do |span|
          tracer.in_span('pool.get') { |child| expect(child.recording?).to be(false) }

          span
        end

        expect(orphan.recording?).to be(false)
        expect(orphan.context.sampled?).to be(false)
        expect(tracing_collector.spans.map { |s| [s.name, s.parent&.span_id] }).to eq(
          [
            ['GET /orders', nil],
            ['Order Load', Upfluence::Tracing::Testing.span_id(1)],
            ['consume', nil]
          ]
        )
      end

      it 'follows a sampled remote parent whatever the kind' do
        context = Upfluence::Tracing.current_context.with_remote_span_context(span_context(10, 11))

        Upfluence::Tracing.with_context(context) { tracer.start_span('child', kind: :client).finish }

        expect(tracing_collector.spans.map(&:name)).to eq(['child'])
      end

      it 'follows an unsampled remote parent' do
        context = Upfluence::Tracing.current_context.with_remote_span_context(span_context(10, 11, sampled: false))

        span = Upfluence::Tracing.with_context(context) { tracer.start_span('child') }

        expect(span.recording?).to be(false)
        expect(span.context).to eq(span_context(10, 1, sampled: false))
      end
    end
  end

  describe '#tracer' do
    it 'joins the scopes and merges the attributes, the child overriding the parent' do
      child = tracer.tracer('shopify', provider: 'shopify', env: 'staging').tracer('orders', env: 'production')

      child.in_span('fetch', attributes: { 'env' => 'test' }) { nil }
      tracer.tracer('').in_span('plain') { nil }

      expect(tracing_collector.spans.map { |s| [s.name, s.scope, s.attributes] }).to eq(
        [
          ['fetch', 'shopify.orders', { 'provider' => 'shopify', 'env' => 'test' }],
          ['plain', '', {}]
        ]
      )
      expect(child.scope).to eq('shopify.orders')
      expect(tracer.scope).to eq('')
    end
  end

  describe 'metrics' do
    let(:stats) { Upfluence::Stats::Collector::Static.new }
    let(:scope) { Upfluence::Stats::RootScope.new(stats).scope('app', env: 'test') }

    let(:want) do
      [
        ['tracing_sampling_decisions_total', { decision: 'drop', parent: 'none', kind: 'internal' }, 1],
        ['tracing_sampling_decisions_total', { decision: 'record_and_sample', parent: 'none', kind: 'server' }, 1],
        ['tracing_spans_collected_total', {}, 1]
      ]
    end

    def counters
      stats.snapshot.counters.map { |c| [c.name, c.labels, c.value] }
    end

    def start_spans(tracer)
      tracer.tracer('child').in_span('foo', kind: :server) { nil }
      tracer.in_span('bar') { nil }

      # No sampling decision is made for the suppressed spans.
      Upfluence::Tracing.suppress { tracer.in_span('buz', kind: :server) { nil } }
    end

    it 'measures the sampler and the collector in the given scope' do
      start_spans(described_class.new(collector: tracing_collector, stats_scope: scope))

      expect(counters).to eq(want)
    end

    it 'measures them in the root scope by default' do
      allow(Upfluence::Stats).to receive(:root_scope).and_return(scope)

      start_spans(described_class.new(collector: tracing_collector))

      expect(counters).to eq(want)
    end
  end
end

RSpec.describe Upfluence::Tracing::NoopTracer do
  include TracingHelpers

  let(:tracer) { Upfluence::Tracing::NOOP_TRACER }

  it 'keeps the span context of the parent for the propagation' do
    parent = span_context(10, 11, remote: true)
    context = Upfluence::Tracing.current_context.with_remote_span_context(parent)

    Upfluence::Tracing.with_context(context) do
      tracer.tracer('child').in_span('foo') do |span|
        expect(span.recording?).to be(false)
        expect(span.context).to eq(parent)
      end

      expect(tracer.start_span('root', new_root: true)).to be(Upfluence::Tracing::NOOP_SPAN)
    end
  end

  it 'raises the exceptions of the block' do
    expect { tracer.in_span('foo') { raise 'boom' } }.to raise_error(RuntimeError, 'boom')
  end
end
