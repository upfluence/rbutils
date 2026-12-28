require 'spec_helper'
require 'net/protocol'
require 'rack/mock'
require 'sentry/test_helper'
require 'support/tracing'
require 'upfluence/error_logger/sentry'

RSpec.describe Upfluence::ErrorLogger::Sentry do
  include Sentry::TestHelper
  include TracingHelpers

  subject(:error_logger) do
    described_class.new do |config|
      config.dsn                       = 'http://key@localhost/1'
      config.transport.transport_class = Sentry::DummyTransport
      config.background_worker_threads = 0
      config.sdk_logger                = Logger.new(nil)
    end
  end

  let(:body) { '{"foo":"bar"}' }
  let(:env) do
    Rack::MockRequest.env_for(
      '/',
      method:         'POST',
      'CONTENT_TYPE' => 'application/json',
      input:          body
    )
  end

  before { error_logger }
  after { Sentry.close }

  describe '#notify' do
    it 'reports the request body already read by the application' do
      env['rack.input'].read
      Sentry.get_current_scope.set_rack_env(env)

      error_logger.notify(RuntimeError.new('boom'))

      expect(last_sentry_event.request.data).to eq(body)
    end

    it 'reports the error outside of a request' do
      error_logger.notify(RuntimeError.new('boom'))

      expect(sentry_events.map(&:request)).to eq([nil])
    end

    it 'tags the event with the current trace and span IDs' do
      span = Upfluence::Tracing::NonRecordingSpan.new(span_context(1, 2))

      Upfluence::Tracing.with_span(span) { error_logger.notify(RuntimeError.new('boom')) }

      expect(last_sentry_event.tags).to include(
        'tracing.trace_id' => Upfluence::Tracing::Testing.trace_id(1),
        'tracing.span_id'  => Upfluence::Tracing::Testing.span_id(2)
      )
    end

    it 'does not tag the event without a current span' do
      error_logger.notify(RuntimeError.new('boom'))

      expect(last_sentry_event.tags.keys).not_to include('tracing.trace_id', 'tracing.span_id')
    end

    it 'applies the level procs and the tag extractors' do
      extractor = double(extract: { 'transaction' => 'Users#get' })

      error_logger.append_tag_extractors(extractor)
      error_logger.notify(Net::ReadTimeout.new)

      event = last_sentry_event

      expect([event.level, event.transaction, event.extra['transaction']]).to eq(
        [:warning, 'Users#get', 'Users#get']
      )
    end
  end

  describe 'RackMiddleware' do
    it 'reports the request body already read by the application' do
      app = lambda do |e|
        e['rack.input'].read

        raise 'boom'
      end

      expect { error_logger.middleware.new(app).call(env) }.to raise_error('boom')
      expect(last_sentry_event.request.data).to eq(body)
    end
  end
end
