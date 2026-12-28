require 'spec_helper'
require 'support/tracing'
require 'upfluence/tracing/collector/batch'

RSpec.describe Upfluence::Tracing::Collector::Batch do
  include TracingHelpers

  let(:exporter_class) do
    Class.new do
      attr_reader :batches, :contexts, :closed

      def initialize(error: nil, gate: nil)
        @error    = error
        @gate     = gate
        @mutex    = Mutex.new
        @cond     = ConditionVariable.new
        @batches  = []
        @contexts = []
        @closed   = false
      end

      def export(spans)
        @mutex.synchronize do
          @batches << spans.map(&:name)
          @contexts << [Upfluence::Tracing.current_context.suppressed?, Upfluence.context.timeout]
          @cond.broadcast
        end

        @gate&.pop

        raise @error if @error
      end

      def wait_for(count)
        @mutex.synchronize do
          deadline = Time.now + 5

          @cond.wait(@mutex, deadline - Time.now) while @batches.length < count && Time.now < deadline
        end
      end

      def close
        @closed = true
      end
    end
  end

  let(:exporter) { exporter_class.new }
  let(:errors) { Queue.new }
  let(:policy) { described_class::Policy.new(max_spans: 2, flush_after: 60) }
  let(:opts) { {} }

  subject(:collector) do
    described_class.new(exporter, policy: policy, error_handler: ->(e) { errors << e }, **opts)
  end

  def span(name)
    span_record(name: name, span_context: span_context(1, 1))
  end

  def reported_errors
    Array.new(errors.size) { errors.pop }.map { |e| [e.class, e.message] }
  end

  after { collector.close }

  it 'fills the missing fields of the policy with the defaults' do
    expect(described_class::Policy.new(max_spans: 4096, flush_after: 1).with_defaults).to eq(
      described_class::Policy.new(
        max_spans: 4096, max_bytes: 4 * 1024 * 1024, max_queue: 4096, flush_after: 1, timeout: 30
      )
    )
  end

  it 'fills the zero and negative fields of the policy with the defaults' do
    [0, -1].each do |value|
      policy = described_class::Policy.new(
        max_spans: value, max_bytes: value, max_queue: value, flush_after: value, timeout: value
      )

      expect(policy.with_defaults).to eq(described_class::DEFAULT_POLICY)
    end
  end

  it 'exports a batch as soon as it is full, without tracing the export and with a deadline' do
    %w[a b c].each { |name| collector.collect(span(name)) }

    exporter.wait_for(1)

    expect(exporter.batches).to eq([%w[a b]])
    expect(exporter.contexts.map(&:first)).to eq([true])
    expect(exporter.contexts.first.last).to be_within(1).of(30)
  end

  context 'with a short flush_after' do
    let(:policy) { described_class::Policy.new(max_spans: 10, flush_after: 0.05) }

    it 'exports a partial batch once its oldest span has waited long enough' do
      collector.collect(span('a'))

      exporter.wait_for(1)

      expect(exporter.batches).to eq([%w[a]])
    end
  end

  context 'with a sizer' do
    let(:policy) { described_class::Policy.new(max_spans: 10, max_bytes: 10, flush_after: 60) }
    let(:opts) { { sizer: ->(s) { s.name.length } } }

    it 'cuts the batches by size, a larger span being exported alone' do
      %w[aaaaaaaaaaaa bbbb cccc dddd].each { |name| collector.collect(span(name)) }

      exporter.wait_for(2)

      expect(exporter.batches).to eq([%w[aaaaaaaaaaaa], %w[bbbb cccc]])

      collector.close

      expect(exporter.batches).to eq([%w[aaaaaaaaaaaa], %w[bbbb cccc], %w[dddd]])
    end
  end

  it 'exports the queued spans when closed, closes the exporter and then ignores the spans' do
    collector.collect(span('a'))
    collector.close
    collector.collect(span('b'))
    collector.close

    expect(exporter.batches).to eq([%w[a]])
    expect(exporter.closed).to be(true)
  end

  context 'when the queue is full' do
    let(:gate) { Queue.new }
    let(:exporter) { exporter_class.new(gate: gate) }
    let(:policy) { described_class::Policy.new(max_spans: 2, max_queue: 2, flush_after: 60) }

    it 'drops the spans and reports it' do
      %w[a b].each { |name| collector.collect(span(name)) }

      exporter.wait_for(1)

      %w[c d e f].each { |name| collector.collect(span(name)) }

      2.times { gate << true }
      collector.close

      expect(exporter.batches).to eq([%w[a b], %w[c d]])
      expect(reported_errors).to eq([[described_class::QueueFullError, '2 spans dropped']])
    end
  end

  context 'when the export fails' do
    let(:exporter) { exporter_class.new(error: IOError.new('unreachable')) }

    it 'reports the error' do
      collector.collect(span('a'))
      collector.close

      expect(reported_errors).to eq([[IOError, 'unreachable']])
    end
  end

  describe 'metrics' do
    let(:gate) { Queue.new }
    let(:stats) { Upfluence::Stats::Collector::Static.new }
    let(:scope) { Upfluence::Stats::RootScope.new(stats).scope('app', env: 'test') }
    let(:opts) { { scope: scope } }
    let(:policy) { described_class::Policy.new(max_spans: 2, max_queue: 2, flush_after: 0.01) }

    def values(snapshots)
      snapshots.to_h do |s|
        [[s.name.delete_prefix('tracing_batch_'), *s.labels.reject { |k, _| k == :collector }.values], s.value]
      end
    end

    def metrics
      snapshot = stats.snapshot

      values(snapshot.counters).merge(values(snapshot.gauges)).merge(
        snapshot.histograms.to_h { |h| [[h.name.delete_prefix('tracing_batch_')], h.count] }
      )
    end

    # The exporter holds a, b and c are queued and d is dropped. e is
    # collected once closed.
    def collect_spans
      collector.collect(span('a'))
      exporter.wait_for(1)

      %w[b c d].each { |name| collector.collect(span(name)) }

      expect(metrics).to eq(
        ['exported_spans_total']                 => 0,
        ['dropped_spans_total', 'queue_full']    => 1,
        ['dropped_spans_total', 'export_failed'] => 0,
        ['dropped_spans_total', 'closed']        => 0,
        ['queued_spans']                         => 2,
        ['export_duration_seconds']              => 0
      )

      2.times { gate << true }
      collector.close
      collector.collect(span('e'))
    end

    it 'labels the metrics with the name of the collector' do
      policy = described_class::Policy.new(flush_after: 60)
      sentry = described_class.new(exporter_class.new, policy: policy, scope: scope, name: 'sentry')
      other  = described_class.new(exporter_class.new, policy: policy, scope: scope)

      2.times { sentry.collect(span('a')) }
      other.collect(span('b'))

      expect(stats.snapshot.gauges.map(&:to_h)).to eq(
        [
          { name: 'tracing_batch_queued_spans', labels: { collector: 'default' }, value: 1 },
          { name: 'tracing_batch_queued_spans', labels: { collector: 'sentry' }, value: 2 }
        ]
      )

      [sentry, other].each(&:close)
    end

    context 'when the exports succeed' do
      let(:exporter) { exporter_class.new(gate: gate) }

      it 'counts the exported and dropped spans, the exports and the queued spans' do
        collect_spans

        expect(metrics).to eq(
          ['exported_spans_total']                 => 3,
          ['dropped_spans_total', 'queue_full']    => 1,
          ['dropped_spans_total', 'export_failed'] => 0,
          ['dropped_spans_total', 'closed']        => 1,
          ['queued_spans']                         => 0,
          %w[export_total success]                 => 2,
          ['export_duration_seconds']              => 2
        )
      end
    end

    context 'when the exports fail' do
      let(:exporter) { exporter_class.new(gate: gate, error: IOError.new('unreachable')) }

      it 'counts the spans as dropped' do
        collect_spans

        expect(metrics).to eq(
          ['exported_spans_total']                 => 0,
          ['dropped_spans_total', 'queue_full']    => 1,
          ['dropped_spans_total', 'export_failed'] => 3,
          ['dropped_spans_total', 'closed']        => 1,
          ['queued_spans']                         => 0,
          %w[export_total failed]                  => 2,
          ['export_duration_seconds']              => 2
        )
      end
    end
  end

  it 'exports in a forked process the spans it collected, not the ones of its parent', if: Process.respond_to?(:fork) do
    reader, writer = IO.pipe

    collector.collect(span('parent'))

    pid = fork do
      reader.close
      collector.collect(span('child'))
      collector.close
      writer.puts(exporter.batches.inspect)
      writer.close
      exit!(0)
    end

    writer.close
    Process.wait(pid)

    expect(reader.read.chomp).to eq('[["child"]]')

    collector.close

    expect(exporter.batches).to eq([%w[parent]])
  end
end
