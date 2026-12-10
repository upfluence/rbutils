require 'spec_helper'
require 'support/tracing'
require 'upfluence/logger'

RSpec.describe Upfluence::Logger::Formatter do
  include TracingHelpers

  let(:formatter) { described_class.new }

  def message(msg = 'hello')
    formatter.call('INFO', Time.utc(2026, 12, 10, 12, 0, 0), nil, msg).sub(/\A\[I [^\]]*\] /, '')
  end

  it 'leaves the message untouched without a span' do
    expect(message).to eq("hello\n")
  end

  it 'appends the identifiers of the current span and the listed baggage keys' do
    previous = Upfluence::Tracing.log_baggage_keys
    Upfluence::Tracing.log_baggage_keys = %w[tenant]

    context = Upfluence::Tracing::Context::EMPTY
              .with_span(Upfluence::Tracing::NonRecordingSpan.new(span_context(1, 2)))
              .with_baggage(Upfluence::Tracing::Baggage::EMPTY.set('tenant', 'acme').set('user', '42'))

    expect(Upfluence::Tracing.with_context(context) { message }).to eq(
      'hello tracing.trace_id=00000000000000000000000000000001 ' \
      "tracing.span_id=0000000000000002 tracing.baggage.tenant=acme\n"
    )
  ensure
    Upfluence::Tracing.log_baggage_keys = previous
  end
end
