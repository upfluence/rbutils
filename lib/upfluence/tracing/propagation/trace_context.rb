require 'upfluence/tracing/context'
require 'upfluence/tracing/span_context'

module Upfluence
  module Tracing
    module Propagation
      # Propagates the span context through the W3C traceparent and
      # tracestate headers.
      class TraceContext
        TRACEPARENT = 'traceparent'.freeze
        TRACESTATE  = 'tracestate'.freeze

        TRACEPARENT_PATTERN = /\A([0-9a-f]{2})-([0-9a-f]{32})-([0-9a-f]{16})-([0-9a-f]{2})(-.*)?\z/.freeze

        def inject(carrier, context: Tracing.current_context)
          span_context = context.span_context

          return unless span_context.valid?

          carrier[TRACEPARENT] = format(
            '00-%<trace_id>s-%<span_id>s-%<flags>02x',
            trace_id: span_context.trace_id,
            span_id:  span_context.span_id,
            flags:    span_context.trace_flags
          )

          carrier[TRACESTATE] = span_context.trace_state unless span_context.trace_state.empty?
        end

        def extract(carrier, context: Tracing.current_context)
          span_context = parse_traceparent(carrier[TRACEPARENT], carrier[TRACESTATE])

          return context if span_context.nil?

          context.with_remote_span_context(span_context)
        end

        private

        def parse_traceparent(header, trace_state)
          match = TRACEPARENT_PATTERN.match(header.to_s)

          return nil if match.nil?

          version, trace_id, span_id, flags, rest = match.captures

          return nil if version == 'ff' || (version == '00' && rest)
          return nil unless Tracing.valid_trace_id?(trace_id) && Tracing.valid_span_id?(span_id)

          SpanContext.new(
            trace_id:    trace_id,
            span_id:     span_id,
            trace_flags: flags.to_i(16),
            trace_state: TraceState.parse(trace_state)
          )
        end
      end
    end
  end
end
