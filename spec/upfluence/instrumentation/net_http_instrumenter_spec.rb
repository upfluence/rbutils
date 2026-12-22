require 'spec_helper'
require 'socket'
require 'support/tracing'
require 'upfluence/instrumentation/net_http_instrumenter'

RSpec.describe Upfluence::Instrumentation::NetHTTPInstrumenter do
  include TracingHelpers

  let(:tracer) { build_tracer }
  let(:requests) { Queue.new }
  let(:server) { TCPServer.new('127.0.0.1', 0) }
  let(:port) { server.addr[1] }
  let(:responses) { Hash.new('HTTP/1.1 200 OK') }

  around do |example|
    thread = Thread.new { serve }

    described_class.install(tracer: tracer)

    example.run
  ensure
    described_class.uninstall
    thread&.kill
    server.close
  end

  def serve
    loop do
      client = server.accept
      lines  = []

      while (line = client.gets) && line != "\r\n"
        lines << line.chomp
      end

      request_line, *headers = lines
      requests << [request_line, headers.to_h { |h| h.split(': ', 2).then { |k, v| [k.downcase, v] } }]

      if request_line.start_with?('POST /drop')
        client.close

        next
      end

      client.write("#{responses[request_line]}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      client.close
    end
  end

  def http
    Net::HTTP.new('127.0.0.1', port)
  end

  def attributes(method, path, code = nil)
    {
      'http.request.method'       => method,
      'url.scheme'                => 'http',
      'server.address'            => '127.0.0.1',
      'server.port'               => port,
      'url.path'                  => path,
      'http.response.status_code' => code
    }.compact
  end

  it 'records a client span, child of the current span, and injects the context' do
    baggage = Upfluence::Tracing::Baggage::EMPTY.set('tenant', 'acme')
    request = Net::HTTP::Get.new('/orders?secret=1')

    Upfluence::Tracing.with_baggage(baggage) do
      tracer.in_span('parent') { http.start { |h| h.request(request) } }
    end

    _, headers = requests.pop

    expect(headers.slice('traceparent', 'baggage')).to eq(
      'traceparent' => '00-00000000000000000000000000000001-0000000000000002-01',
      'baggage'     => 'tenant=acme'
    )
    expect(tracing_collector.spans).to eq(
      [
        span_record(
          name:         'GET',
          kind:         :client,
          span_context: span_context(1, 2),
          parent:       span_context(1, 1),
          attributes:   attributes('GET', '/orders', 200)
        ),
        span_record(name: 'parent', span_context: span_context(1, 1))
      ]
    )
  end

  it 'does not send the headers of a previous call when a request is reused' do
    described_class.install(tracer: Upfluence::Tracing::NOOP_TRACER)

    baggage = Upfluence::Tracing::Baggage::EMPTY.set('tenant', 'acme')
    request = Net::HTTP::Get.new('/orders')

    tracer.in_span('parent') do
      Upfluence::Tracing.with_baggage(baggage) { http.request(request) }
    end

    http.request(request)

    sent = Array.new(2) { requests.pop.last.slice('traceparent', 'baggage') }

    expect(sent).to eq(
      [
        {
          'traceparent' => '00-00000000000000000000000000000001-0000000000000001-01',
          'baggage'     => 'tenant=acme'
        },
        {}
      ]
    )
  end

  it 'restores the headers set by the caller, even when the request fails' do
    request = Net::HTTP::Post.new('/drop', 'baggage' => 'tenant=caller')
    baggage = Upfluence::Tracing::Baggage::EMPTY.set('tenant', 'acme')

    expect do
      Upfluence::Tracing.with_baggage(baggage) { http.request(request) }
    end.to raise_error(EOFError)

    expect(requests.pop.last['baggage']).to eq('tenant=acme')
    expect([request['traceparent'], request['baggage']]).to eq([nil, 'tenant=caller'])
  end

  it 'records a single span when the connection is not started' do
    http.request(Net::HTTP::Get.new('/orders'))

    expect(tracing_collector.spans.map(&:name)).to eq(['GET'])
  end

  it 'sets the status to error for error responses' do
    responses['GET /missing HTTP/1.1'] = 'HTTP/1.1 404 Not Found'

    http.request(Net::HTTP::Get.new('/missing'))

    expect(tracing_collector.spans.map { |s| [s.attributes, s.status] }).to eq(
      [
        [
          attributes('GET', '/missing', 404),
          Upfluence::Tracing::Record::Status.new(code: :error, description: 'Not Found')
        ]
      ]
    )
  end

  it 'records the exceptions and raises them again' do
    expect { http.request(Net::HTTP::Post.new('/drop')) }.to raise_error(EOFError)

    span = tracing_collector.spans.first

    expect(span.attributes).to eq(attributes('POST', '/drop'))
    expect(span.events.map { |e| e.attributes['exception.type'] }).to eq(['EOFError'])
    expect(span.status.code).to eq(:error)
  end

  it 'uses the filter and the span name' do
    described_class.install(
      tracer:    tracer,
      filter:    ->(_http, req) { req.path != '/skipped' },
      span_name: ->(http, req) { "#{req.method} #{http.address}" }
    )

    http.request(Net::HTTP::Get.new('/skipped'))
    http.request(Net::HTTP::Get.new('/orders'))

    expect(tracing_collector.spans.map(&:name)).to eq(['GET 127.0.0.1'])
  end

  it 'neither traces nor propagates the context of the suppressed requests' do
    baggage = Upfluence::Tracing::Baggage::EMPTY.set('tenant', 'acme')

    tracer.in_span('parent') do
      Upfluence::Tracing.with_baggage(baggage) do
        Upfluence::Tracing.suppress { http.request(Net::HTTP::Get.new('/spans')) }
      end
    end

    expect(requests.pop.last.keys & %w[traceparent tracestate baggage]).to be_empty
    expect(tracing_collector.spans.map(&:name)).to eq(['parent'])
  end

  it 'does nothing once uninstalled' do
    described_class.uninstall

    http.request(Net::HTTP::Get.new('/orders'))

    _, headers = requests.pop

    expect(headers).not_to include('traceparent')
    expect(tracing_collector.spans).to be_empty
  end
end
