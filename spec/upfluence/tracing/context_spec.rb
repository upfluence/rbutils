require 'spec_helper'
require 'support/tracing'

RSpec.describe Upfluence::Tracing::Context do
  include TracingHelpers

  let(:span) { Upfluence::Tracing::NonRecordingSpan.new(span_context(1, 1)) }
  let(:baggage) { Upfluence::Tracing::Baggage::EMPTY.set('tenant', 'acme') }

  describe 'Upfluence::Tracing.with_span' do
    it 'makes the span current within the block and restores the previous one' do
      Upfluence::Tracing.with_baggage(baggage) do
        Upfluence::Tracing.with_span(span) do |current|
          expect(current).to be(span)
          expect(Upfluence::Tracing.current_span).to be(span)
          expect(Upfluence::Tracing.current_baggage).to be(baggage)
        end

        expect(Upfluence::Tracing.current_span).to be(Upfluence::Tracing::NOOP_SPAN)
      end

      expect(Upfluence::Tracing.current_baggage).to be(Upfluence::Tracing::Baggage::EMPTY)
    end

    it 'restores the previous span when the block raises' do
      expect { Upfluence::Tracing.with_span(span) { raise 'boom' } }.to raise_error(RuntimeError)

      expect(Upfluence::Tracing.current_span).to be(Upfluence::Tracing::NOOP_SPAN)
    end
  end

  describe '#with_remote_span_context' do
    it 'flags the span context as remote' do
      context = described_class::EMPTY.with_remote_span_context(span_context(1, 1))

      expect(context.span_context).to eq(span_context(1, 1, remote: true))
      expect(context.span.recording?).to be(false)
    end
  end

  describe 'thread wrapper' do
    it 'gives the context of the parent to an Upfluence::Thread, as it was when created' do
      thread = nil
      gate   = Queue.new

      Upfluence::Tracing.with_baggage(baggage) do
        Upfluence::Tracing.with_span(span) do
          thread = Upfluence::Thread.new do
            gate.pop

            [Upfluence::Tracing.current_span, Upfluence::Tracing.current_baggage]
          end
        end
      end

      gate << true

      expect(thread.value).to eq([span, baggage])
    end

    it 'does not give the context to a plain thread' do
      Upfluence::Tracing.with_span(span) do
        expect(Thread.new { Upfluence::Tracing.current_span }.value).to be(Upfluence::Tracing::NOOP_SPAN)
      end
    end
  end
end
