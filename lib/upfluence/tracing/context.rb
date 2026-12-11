require 'upfluence/thread'
require 'upfluence/tracing/baggage'
require 'upfluence/tracing/span'

module Upfluence
  module Tracing
    CONTEXT_KEY = :upfluence_tracing_context

    # What is carried along the execution: the current span, parent of the
    # spans started from it, the baggage, and whether the tracers are
    # suppressed. It is immutable, the current context is stored in a
    # fiber-local variable.
    class Context
      attr_reader :span, :baggage

      def initialize(span: NOOP_SPAN, baggage: Baggage::EMPTY, suppressed: false)
        @span       = span
        @baggage    = baggage
        @suppressed = suppressed

        freeze
      end

      EMPTY = new

      def span_context
        @span.context
      end

      def with_span(span)
        Context.new(span: span, baggage: @baggage, suppressed: @suppressed)
      end

      # Returns a context whose parent is the given span context, flagged as
      # remote. It is meant for propagators extracting the span context of
      # an incoming request.
      def with_remote_span_context(span_context)
        with_span(NonRecordingSpan.new(span_context.with_remote))
      end

      def with_baggage(baggage)
        Context.new(span: @span, baggage: baggage, suppressed: @suppressed)
      end

      def suppressed?
        @suppressed
      end

      # Returns a context in which the tracers start non recording spans.
      def with_suppressed
        Context.new(span: @span, baggage: @baggage, suppressed: true)
      end

      # Captures the context of the thread creating an Upfluence::Thread so
      # that it is the context of the new thread.
      class ThreadWrapper
        class << self
          def capture
            new(::Thread.current[CONTEXT_KEY])
          end
        end

        def initialize(context)
          @context = context
        end

        def wrap_thread(_thr, block)
          return block.call if @context.nil?

          Tracing.with_context(@context) { block.call }
        end
      end

      ::Upfluence::Thread.register_wrapper :tracing, ThreadWrapper
    end

    class << self
      def current_context
        ::Thread.current[CONTEXT_KEY] || Context::EMPTY
      end

      # Makes the context current for the duration of the block.
      def with_context(context)
        previous = ::Thread.current[CONTEXT_KEY]
        ::Thread.current[CONTEXT_KEY] = context

        yield context
      ensure
        ::Thread.current[CONTEXT_KEY] = previous
      end

      def current_span
        current_context.span
      end

      def with_span(span)
        with_context(current_context.with_span(span)) { yield span }
      end

      def current_baggage
        current_context.baggage
      end

      def with_baggage(baggage)
        with_context(current_context.with_baggage(baggage)) { yield baggage }
      end

      # Runs the block without recording spans: the tracers start non
      # recording spans carrying the current span context. It keeps the
      # tracing backends from tracing their own exports, e.g. the Net::HTTP
      # requests of a collector.
      def suppress(&block)
        with_context(current_context.with_suppressed, &block)
      end
    end
  end
end
