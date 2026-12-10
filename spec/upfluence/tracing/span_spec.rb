require 'spec_helper'
require 'support/tracing'

RSpec.describe Upfluence::Tracing::RecordingSpan do
  include TracingHelpers

  let(:span) { build_tracer.start_span('foo') }

  def finished
    span.finish

    tracing_collector.spans.first
  end

  describe '#set_attributes' do
    it 'stringifies the keys, normalizes the values and lets the last value win' do
      span.set_attributes(count: 1, 'name' => :bar, 'skipped' => nil, '' => 'empty')
      span.set_attributes('count' => 2, 'ratio' => 0.5, 'ok' => true)

      expect(finished.attributes).to eq('count' => 2, 'name' => 'bar', 'ratio' => 0.5, 'ok' => true)
    end
  end

  describe '#set_status' do
    it 'keeps the description of errors only' do
      span.set_status(:error, 'boom')

      expect(finished.status).to eq(Upfluence::Tracing::Record::Status.new(code: :error, description: 'boom'))
    end

    it 'ignores unset' do
      span.set_status(:error, 'boom')
      span.set_status(:unset)

      expect(finished.status.code).to eq(:error)
    end

    it 'makes ok final' do
      span.set_status(:ok, 'ignored')
      span.set_status(:error, 'boom')

      expect(finished.status).to eq(Upfluence::Tracing::Record::Status.new(code: :ok))
    end
  end

  describe '#add_event' do
    it 'timestamps the event' do
      tracing_clock.advance(2)
      span.add_event('retry', attempt: 2)

      expect(finished.events).to eq(
        [
          Upfluence::Tracing::Record::Event.new(
            name: 'retry', time: TracingHelpers::T0 + 2, attributes: { 'attempt' => 2 }
          )
        ]
      )
    end
  end

  describe '#record_exception' do
    it 'ignores nil and lets the attributes override the exception ones' do
      span.record_exception(nil)
      span.record_exception(KeyError.new('missing'), 'exception.type' => 'custom', 'key' => 'id')

      expect(finished.events.map(&:attributes)).to eq(
        [{ 'exception.message' => 'missing', 'exception.type' => 'custom', 'key' => 'id' }]
      )
    end
  end

  describe '#finish' do
    it 'collects the span once and ignores the later calls' do
      span.name = 'renamed'
      record = finished

      span.finish
      span.name = 'too late'
      span.set_attributes('late' => true)
      span.add_event('late')
      span.set_status(:error, 'late')

      expect(tracing_collector.spans).to eq([record])
      expect(record.name).to eq('renamed')
      expect(record).to be_frozen
      expect(record.attributes).to be_frozen
      expect(record.events).to be_frozen
    end
  end
end

RSpec.describe Upfluence::Tracing::NonRecordingSpan do
  it 'accepts the span interface without recording anything' do
    span = described_class.new

    span.name = 'foo'
    span.set_attributes('foo' => 1)
    span.add_event('foo')
    span.record_exception(RuntimeError.new)
    span.set_status(:error, 'boom')
    span.finish

    expect(span.recording?).to be(false)
    expect(span.context).to eq(Upfluence::Tracing::SpanContext::INVALID)
  end
end
