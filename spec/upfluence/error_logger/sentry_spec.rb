require 'spec_helper'
require 'net/protocol'
require 'support/tracing'
require 'upfluence/error_logger/sentry'

RSpec.describe Upfluence::ErrorLogger::Sentry do
  include TracingHelpers

  subject(:error_logger) do
    described_class.new do |config|
      config.dsn                       = 'http://key@localhost/1'
      config.transport.transport_class = Sentry::DummyTransport
      config.background_worker_threads = 0
      config.sdk_logger                = Logger.new(nil)
    end
  end

  after { Sentry.close }

  def event
    Sentry.get_current_client.transport.events.last
  end

  it 'tags the event with the current trace and span IDs' do
    span = Upfluence::Tracing::NonRecordingSpan.new(span_context(1, 2))

    Upfluence::Tracing.with_span(span) { error_logger.notify(RuntimeError.new('boom')) }

    expect(event.tags).to include(
      'tracing.trace_id' => Upfluence::Tracing::Testing.trace_id(1),
      'tracing.span_id'  => Upfluence::Tracing::Testing.span_id(2)
    )
  end

  it 'does not tag the event without a current span' do
    error_logger.notify(RuntimeError.new('boom'))

    expect(event.tags.keys).not_to include('tracing.trace_id', 'tracing.span_id')
  end

  it 'applies the level procs and the tag extractors' do
    extractor = double(extract: { 'transaction' => 'Users#get' })

    error_logger.append_tag_extractors(extractor)
    error_logger.notify(Net::ReadTimeout.new)

    expect([event.level, event.transaction, event.extra['transaction']]).to eq(
      [:warning, 'Users#get', 'Users#get']
    )
  end
end
