require 'spec_helper'
require 'support/tracing'

RSpec.describe Upfluence::Tracing::LogFields do
  include TracingHelpers

  let(:context) do
    Upfluence::Tracing::Context::EMPTY
      .with_span(Upfluence::Tracing::NonRecordingSpan.new(span_context(1, 2)))
      .with_baggage(Upfluence::Tracing::Baggage::EMPTY.set('tenant', 'acme corp').set('user', '42'))
  end

  describe '.extract' do
    it 'returns the span identifiers and the listed baggage keys' do
      expect(described_class.extract(context, baggage_keys: %w[tenant missing])).to eq(
        'tracing.trace_id'       => Upfluence::Tracing::Testing.trace_id(1),
        'tracing.span_id'        => Upfluence::Tracing::Testing.span_id(2),
        'tracing.baggage.tenant' => 'acme corp'
      )
    end

    it 'reads the current context and the configured baggage keys by default' do
      previous = Upfluence::Tracing.log_baggage_keys
      Upfluence::Tracing.log_baggage_keys = %i[user]

      fields = Upfluence::Tracing.with_context(context) { described_class.extract }

      expect(fields.keys).to eq(%w[tracing.trace_id tracing.span_id tracing.baggage.user])
    ensure
      Upfluence::Tracing.log_baggage_keys = previous
    end

    it 'returns nothing without a span nor baggage' do
      expect(described_class.extract).to eq({})
    end
  end

  describe '.format' do
    it 'quotes the values when needed' do
      expect(described_class.format('a' => 'b', 'c' => 'd e', 'f' => '', 'g' => 'h"i', 'j' => 1)).to eq(
        'a=b c="d e" f="" g="h\"i" j=1'
      )
    end
  end
end
