require 'net/http'
require 'upfluence/tracing'

module Upfluence
  module Instrumentation
    # Traces the requests sent with Net::HTTP. Once installed, every request
    # gets a client span, child of the current span, and the trace context
    # and the baggage are added to its headers while it is sent. Responses
    # with a status of 400 or above set the span status to error, as do the
    # exceptions raised by the request. The requests sent within
    # Tracing.suppress are left untouched.
    #
    #   Upfluence::Instrumentation::NetHTTPInstrumenter.install
    #
    # Installing it patches Net::HTTP for the whole process.
    module NetHTTPInstrumenter
      Attrs = Tracing::HTTPAttributes

      Config = Struct.new(:tracer, :propagator, :request_filter, :span_name, keyword_init: true)

      class << self
        attr_reader :config

        # The filter takes the Net::HTTP instance and the request and returns
        # false for the requests not to trace, the span name block takes the
        # same arguments and replaces the default name, the method. The
        # tracer defaults to Upfluence::Tracing.tracer, read on every request.
        def install(tracer: nil, propagator: Tracing::Propagation::DEFAULT, filter: nil, span_name: nil)
          @config = Config.new(
            tracer: tracer, propagator: propagator, request_filter: filter, span_name: span_name
          ).freeze

          ::Net::HTTP.prepend(Request) unless ::Net::HTTP <= Request
        end

        # Stops tracing the requests. Net::HTTP stays patched but the patch
        # does nothing.
        def uninstall
          @config = nil
        end
      end

      # Writes the headers of a request and puts back the original ones with
      # restore: the caller can send the same request again, from another
      # context.
      class RequestCarrier
        def initialize(req)
          @req      = req
          @original = {}
        end

        def [](key)
          @req[key]
        end

        def []=(key, value)
          @original[key] = @req.get_fields(key) unless @original.key?(key)
          @req[key]      = value
        end

        def restore
          @original.each { |key, values| @req[key] = values }
        end
      end

      module Request
        def request(req, body = nil, &block)
          config = NetHTTPInstrumenter.config

          # Net::HTTP calls request again once the connection is started.
          return super if config.nil? || !started?
          return super if Tracing.current_context.suppressed?
          return super if config.request_filter && !config.request_filter.call(self, req)

          tracer = config.tracer || Tracing.tracer
          name   = config.span_name ? config.span_name.call(self, req) : req.method

          tracer.in_span(name, kind: :client, attributes: tracing_attributes(req)) do |span|
            carrier = RequestCarrier.new(req)

            begin
              config.propagator.inject(carrier)

              super(req, body, &block).tap { |response| trace_response(span, response) }
            ensure
              carrier.restore
            end
          end
        end

        private

        def tracing_attributes(req)
          {
            Attrs::METHOD  => req.method,
            Attrs::SCHEME  => use_ssl? ? 'https' : 'http',
            Attrs::ADDRESS => address,
            Attrs::PORT    => port,
            Attrs::PATH    => req.path.split('?', 2).first
          }
        end

        def trace_response(span, response)
          code = response.code.to_i

          span.set_attributes(Attrs::STATUS_CODE => code)
          span.set_status(:error, response.message) if code >= 400
        end
      end
    end
  end
end
