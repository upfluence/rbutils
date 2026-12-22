require 'rack/body_proxy'
require 'rack/utils'
require 'upfluence/http/route_resolver'
require 'upfluence/tracing'
require 'upfluence/tracing/http_attributes'

module Upfluence
  module HTTP
    module Middleware
      # Starts a server span per request, child of the trace context found in
      # the request headers, and makes it current with the extracted baggage
      # until the response body is closed. The span is named after the method
      # and the resolved route, e.g. "GET /users/:id".
      #
      # The ID of the traces started here, sampled or not, is returned in a
      # response header, for the clients to report it. The callers sending a
      # trace context already know it.
      class Tracing
        Attrs = ::Upfluence::Tracing::HTTPAttributes

        TRACE_ID_HEADER = 'x-upfluence-trace-id'.freeze

        UNTRACED_PATHS = %w[/healthcheck /metrics].freeze
        DEFAULT_FILTER = ->(env) { !UNTRACED_PATHS.include?(env['PATH_INFO']) }

        # The filter returns false for the requests not to trace, the span
        # name block takes the env and replaces the default name. The tracer
        # defaults to Upfluence::Tracing.tracer, read on every request. The
        # response header is the lowercase name of the header holding the
        # trace ID, nil not to return it.
        def initialize(app, tracer: nil, propagator: ::Upfluence::Tracing::Propagation::DEFAULT,
                       filter: DEFAULT_FILTER, span_name: nil, response_header: TRACE_ID_HEADER)
          @app             = app
          @tracer          = tracer
          @propagator      = propagator
          @filter          = filter
          @span_name       = span_name
          @response_header = response_header
        end

        def call(env)
          return @app.call(env) unless @filter.call(env)

          context = @propagator.extract(
            ::Upfluence::Tracing::Propagation::RackEnvCarrier.new(env),
            context: ::Upfluence::Tracing.current_context
          )

          span      = ::Upfluence::Tracing.with_context(context) { start_span(env) }
          new_trace = !context.span_context.valid? && span.context.valid?
          context   = context.with_span(span)

          status, headers, body = ::Upfluence::Tracing.with_context(context) { @app.call(env) }
          headers = headers.merge(@response_header => span.context.trace_id) if new_trace && @response_header

          [status, headers, BodyProxy.new(body, context) { finish(span, env, status) }]
        rescue Exception => e
          if span
            span.record_exception(e)
            span.set_status(:error, e.message)
            finish(span, env, nil)
          end

          raise
        end

        private

        def tracer
          @tracer || ::Upfluence::Tracing.tracer
        end

        def start_span(env)
          tracer.start_span(
            @span_name ? @span_name.call(env) : request_method(env),
            kind:       :server,
            attributes: request_attributes(env)
          )
        end

        def request_method(env)
          env['REQUEST_METHOD'].to_s.empty? ? 'GET' : env['REQUEST_METHOD']
        end

        def request_attributes(env)
          host, port = server_address(env)
          path = "#{env['SCRIPT_NAME']}#{env['PATH_INFO']}"

          {
            Attrs::METHOD  => request_method(env),
            Attrs::SCHEME  => env['rack.url_scheme'],
            Attrs::ADDRESS => host,
            Attrs::PORT    => port,
            Attrs::PATH    => path.empty? ? '/' : path
          }
        end

        def server_address(env)
          return Attrs.split_host_port(env['HTTP_HOST']) if env['HTTP_HOST']

          host, = Attrs.split_host_port(env['SERVER_NAME'])
          port  = env['SERVER_PORT'].to_s

          [host, /\A\d+\z/.match?(port) ? port.to_i : nil]
        end

        def finish(span, env, status)
          return span.finish unless span.recording?

          code = status&.to_i

          span.set_attributes(Attrs::STATUS_CODE => code)

          route = RouteResolver.resolve(env, code)

          if route != RouteResolver::UNEXPECTED_ROUTE
            span.set_attributes(Attrs::ROUTE => route)
            span.name = "#{request_method(env)} #{route}" unless @span_name
          end

          span.set_status(:error, Rack::Utils::HTTP_STATUS_CODES[code]) if code && code >= 500
          span.finish
        end

        # Makes the context current while the body is closed, so that the
        # middlewares logging when the body is closed see the span.
        class BodyProxy < Rack::BodyProxy
          def initialize(body, context, &block)
            super(body, &block)

            @context = context
          end

          def close
            ::Upfluence::Tracing.with_context(@context) { super }
          end
        end
      end
    end
  end
end
