require 'spec_helper'
require 'rack/mock'
require 'sinatra/base'
require 'support/tracing'
require 'upfluence/http/builder'
require 'upfluence/http/middleware/handle_exception'
require 'upfluence/http/middleware/tracing'

RSpec.describe Upfluence::HTTP::Middleware::Tracing do
  include TracingHelpers

  let(:tracer) { build_tracer }
  let(:seen) { [] }

  let(:endpoint) do
    seen = self.seen

    Class.new(Sinatra::Base) do
      set :raise_errors, true
      set :show_exceptions, false

      get('/:id') do
        seen << [Upfluence::Tracing.current_span.context, Upfluence::Tracing.current_baggage['tenant']]

        'ok'
      end

      get('/fail/now') { 503 }
      post('/boom/now') { raise ArgumentError, 'boom' }
    end
  end

  let(:opts) { {} }

  let(:app) do
    endpoint = self.endpoint
    opts     = { tracer: tracer }.merge(self.opts)

    Upfluence::HTTP::Builder.new do
      use Upfluence::HTTP::Middleware::Tracing, **opts

      map('/users') { run endpoint }
      map('/healthcheck') { run ->(_env) { [200, {}, ['ok']] } }
    end
  end

  def request(method, path, headers = {})
    Rack::MockRequest.new(app).request(method.to_s.upcase, path, headers)
  end

  def attributes(method, path, code, host: 'example.org', port: 80)
    {
      'http.request.method'       => method,
      'url.scheme'                => 'http',
      'server.address'            => host,
      'server.port'               => port,
      'url.path'                  => path,
      'http.response.status_code' => code
    }.compact
  end

  it 'serves the requests with a malformed baggage' do
    response = request(:get, '/users/42', 'HTTP_BAGGAGE' => ';')

    expect([response.status, seen]).to eq([200, [[span_context(1, 1), nil]]])
  end

  it 'reads the server address from the host header' do
    request(:get, '/users/42', 'HTTP_HOST' => 'localhost:9292')

    expect(tracing_collector.spans.first.attributes).to eq(
      attributes('GET', '/users/42', 200, host: 'localhost', port: 9292).merge('http.route' => '/users/:id')
    )
  end

  it 'records a server span named after the route' do
    response = request(:get, 'http://example.org:8080/users/42?secret=1')

    expect(response.status).to eq(200)
    expect(tracing_collector.spans).to eq(
      [
        span_record(
          name:         'GET /users/:id',
          kind:         :server,
          span_context: span_context(1, 1),
          attributes:   attributes('GET', '/users/42', 200, port: 8080).merge('http.route' => '/users/:id')
        )
      ]
    )
    expect(seen).to eq([[span_context(1, 1), nil]])
  end

  it 'continues the incoming trace and makes the baggage current' do
    request(
      :get,
      '/users/42',
      'HTTP_TRACEPARENT' => '00-0000000000000000000000000000000a-000000000000000b-01',
      'HTTP_BAGGAGE'     => 'tenant=acme'
    )

    expect(tracing_collector.spans.map { |s| [s.span_context, s.parent] }).to eq(
      [[span_context(10, 1), span_context(10, 11, remote: true)]]
    )
    expect(seen).to eq([[span_context(10, 1), 'acme']])
  end

  it 'sets the status to error for server errors' do
    request(:get, '/users/fail/now')

    expect(tracing_collector.spans.map(&:status)).to eq(
      [Upfluence::Tracing::Record::Status.new(code: :error, description: 'Service Unavailable')]
    )
  end

  it 'does not name the span after unexpected routes' do
    request(:get, '/missing')

    expect(tracing_collector.spans.map { |s| [s.name, s.attributes['http.route'], s.status.code] }).to eq(
      [['GET', nil, :unset]]
    )
  end

  it 'records the exceptions and raises them again' do
    expect { request(:post, '/users/boom/now') }.to raise_error(ArgumentError, 'boom')

    span = tracing_collector.spans.first

    expect(span.name).to eq('POST /users/boom/now')
    expect(span.attributes).to eq(attributes('POST', '/users/boom/now', nil).merge('http.route' => '/users/boom/now'))
    expect(span.events.map { |e| e.attributes['exception.type'] }).to eq(['ArgumentError'])
    expect(span.status).to eq(Upfluence::Tracing::Record::Status.new(code: :error, description: 'boom'))
  end

  it 'records the exceptions caught by HandleException' do
    endpoint = self.endpoint
    tracer   = self.tracer
    app      = Upfluence::HTTP::Builder.new do
      use Upfluence::HTTP::Middleware::Tracing, tracer: tracer
      use Upfluence::HTTP::Middleware::HandleException
      map('/users') { run endpoint }
    end

    expect(Rack::MockRequest.new(app).post('/users/boom/now').status).to eq(500)

    span = tracing_collector.spans.first

    expect(span.events.map { |e| e.attributes['exception.message'] }).to eq(['boom'])
    expect(span.status).to eq(
      Upfluence::Tracing::Record::Status.new(code: :error, description: 'Internal Server Error')
    )
  end

  it 'finishes the span when the body is closed, with the span current' do
    logged = []
    inner  = ->(_env) { [200, {}, Rack::BodyProxy.new(['ok']) { logged << Upfluence::Tracing.current_span.context }] }
    status, _headers, body = described_class.new(inner, tracer: tracer).call(Rack::MockRequest.env_for('/'))

    expect(status).to eq(200)
    expect(tracing_collector.spans).to be_empty

    body.close

    expect(logged).to eq([span_context(1, 1)])
    expect(tracing_collector.spans.map(&:name)).to eq(['GET /'])
    expect(Upfluence::Tracing.current_span).to be(Upfluence::Tracing::NOOP_SPAN)
  end

  it 'skips the health checks' do
    response = request(:get, '/healthcheck')

    expect([response.status, response['x-upfluence-trace-id']]).to eq([200, nil])
    expect(tracing_collector.spans).to be_empty
  end

  describe 'the trace ID response header' do
    let(:trace_id) { Upfluence::Tracing::Testing.trace_id(1) }
    let(:valid) { '00-0000000000000000000000000000000a-000000000000000b-01' }

    def returned(headers = {})
      request(:get, '/users/42', headers)['x-upfluence-trace-id']
    end

    it 'is returned when the request carries no valid trace context' do
      expect(returned).to eq(trace_id)
      expect(returned('HTTP_TRACEPARENT' => 'invalid')).to eq(Upfluence::Tracing::Testing.trace_id(2))
    end

    it 'is not returned when the request carries a trace context' do
      expect(returned('HTTP_TRACEPARENT' => valid)).to be_nil
      expect(returned('HTTP_TRACEPARENT' => valid.sub(/01\z/, '00'))).to be_nil
    end

    it 'is returned with the errors rendered by HandleException' do
      endpoint = self.endpoint
      tracer   = self.tracer
      app      = Upfluence::HTTP::Builder.new do
        use Upfluence::HTTP::Middleware::Tracing, tracer: tracer
        use Upfluence::HTTP::Middleware::HandleException
        map('/users') { run endpoint }
      end

      response = Rack::MockRequest.new(app).post('/users/boom/now')

      expect([response.status, response['x-upfluence-trace-id']]).to eq([500, trace_id])
    end

    it 'keeps the headers of the application, even frozen' do
      inner = ->(_env) { [200, { 'x-foo' => 'bar' }.freeze, ['ok']] }

      _, headers, = described_class.new(inner, tracer: tracer).call(Rack::MockRequest.env_for('/'))

      expect(headers).to eq('x-foo' => 'bar', 'x-upfluence-trace-id' => trace_id)
    end

    context 'when the trace is not sampled' do
      let(:tracer) { build_tracer(sampler: Upfluence::Tracing::Sampler::ALWAYS_OFF) }

      it 'is returned' do
        expect(returned).to eq(trace_id)
        expect(tracing_collector.spans).to be_empty
      end
    end

    context 'with the noop tracer' do
      let(:tracer) { Upfluence::Tracing::NOOP_TRACER }

      it 'is not returned' do
        expect(returned).to be_nil
      end
    end

    context 'with another name' do
      let(:opts) { { response_header: 'x-trace' } }

      it 'uses it' do
        response = request(:get, '/users/42')

        expect([response['x-trace'], response['x-upfluence-trace-id']]).to eq([trace_id, nil])
      end
    end

    context 'without a name' do
      let(:opts) { { response_header: nil } }

      it 'is not returned' do
        expect(returned).to be_nil
      end
    end
  end

  context 'with a span name and a filter' do
    let(:opts) do
      { span_name: ->(env) { "users #{env['REQUEST_METHOD']}" }, filter: ->(env) { env['PATH_INFO'] != '/users/1' } }
    end

    it 'uses them' do
      request(:get, '/users/1')
      request(:get, '/users/2')

      expect(tracing_collector.spans.map { |s| [s.name, s.attributes['http.route']] }).to eq(
        [['users GET', '/users/:id']]
      )
    end
  end

  context 'without a tracer' do
    let(:tracer) { nil }

    it 'uses the global tracer' do
      previous = Upfluence::Tracing.tracer
      Upfluence::Tracing.tracer = build_tracer

      request(:get, '/users/42')

      expect(tracing_collector.spans.map(&:name)).to eq(['GET /users/:id'])
    ensure
      Upfluence::Tracing.tracer = previous
    end
  end
end

RSpec.describe Upfluence::Tracing::HTTPAttributes do
  describe '.split_host_port' do
    [
      [nil, [nil, nil]],
      ['example.org', ['example.org', nil]],
      ['example.org:8080', ['example.org', 8080]],
      ['example.org:http', ['example.org', nil]],
      ['[::1]:8080', ['::1', 8080]],
      ['[::1]', ['::1', nil]],
      ['::1', ['::1', nil]]
    ].each do |hostport, want|
      it "splits #{hostport.inspect}" do
        expect(described_class.split_host_port(hostport)).to eq(want)
      end
    end
  end
end
