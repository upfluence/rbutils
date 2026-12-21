require 'spec_helper'
require 'rack/mock'
require 'sentry/test_helper'
require 'upfluence/error_logger/sentry'

RSpec.describe Upfluence::ErrorLogger::Sentry do
  include Sentry::TestHelper

  subject(:error_logger) { described_class.new }

  let(:body) { '{"foo":"bar"}' }
  let(:env) do
    Rack::MockRequest.env_for(
      '/',
      method:         'POST',
      'CONTENT_TYPE' => 'application/json',
      input:          body
    )
  end

  before do
    error_logger
    setup_sentry_test
  end

  after { teardown_sentry_test }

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
