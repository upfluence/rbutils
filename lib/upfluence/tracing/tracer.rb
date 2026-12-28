require 'upfluence/stats'
require 'upfluence/tracing/attributes'
require 'upfluence/tracing/collector'
require 'upfluence/tracing/collector/stats'
require 'upfluence/tracing/context'
require 'upfluence/tracing/record'
require 'upfluence/tracing/sampler'
require 'upfluence/tracing/sampler/stats'
require 'upfluence/tracing/span'

module Upfluence
  module Tracing
    class SystemClock
      def now
        Time.now
      end
    end

    # Generates random identifiers. The trace IDs must be uniformly random for
    # the Ratio sampler to be accurate.
    class RandomIDGenerator
      def new_trace_id
        loop do
          id = Random.bytes(16).unpack1('H*')

          return id unless id == INVALID_TRACE_ID
        end
      end

      def new_span_id
        loop do
          id = Random.bytes(8).unpack1('H*')

          return id unless id == INVALID_SPAN_ID
        end
      end
    end

    module InSpan
      # Starts a span, makes it the current span and yields it. The span is
      # finished when the block returns. If the block raises, the exception
      # is recorded on the span, its status is set to error and the exception
      # is raised again.
      def in_span(name, **opts)
        span = start_span(name, **opts)

        Tracing.with_span(span) { yield span }
      rescue Exception => e
        span&.record_exception(e)
        span&.set_status(:error, e.message)

        raise
      ensure
        span&.finish
      end
    end

    # Creates spans, children of the current span. Finished spans are handed
    # to the collector.
    class Tracer
      include InSpan

      Config = Struct.new(:collector, :sampler, :resource, :id_generator, :clock, keyword_init: true)

      # Children follow their parent, and only the entry points start a
      # trace, see Sampler::EntryPoint.
      DEFAULT_SAMPLER = Sampler.parent_based(Sampler.entry_point)

      attr_reader :scope, :attributes

      # The resource describes the producer of the spans, e.g. the
      # service.name, and is set on every span.
      #
      # The sampler and the collector are measured in the root scope of the
      # stats scope, by Sampler::Stats and Collector::Stats. Do not also wrap
      # them, the spans would be counted twice.
      def initialize(collector:, sampler: DEFAULT_SAMPLER, resource: {},
                     id_generator: RandomIDGenerator.new, clock: SystemClock.new,
                     stats_scope: Upfluence::Stats.root_scope)
        @config = Config.new(
          collector:    Collector::Stats.new(collector, scope: stats_scope),
          sampler:      Sampler::Stats.new(sampler, scope: stats_scope),
          resource:     Attributes.merge({}, resource).freeze,
          id_generator: id_generator,
          clock:        clock
        ).freeze

        @scope      = ''
        @attributes = {}.freeze
      end

      # Returns a child tracer. The name is appended to the scope of the
      # tracer, separated by a dot, and the attributes are added to all the
      # spans it creates.
      def tracer(name, attributes = {})
        dup.tap { |t| t.nest(name, attributes) }
      end

      # Starts a span, child of the current span unless new_root is set. The
      # caller must finish it, prefer in_span. Within Tracing.suppress, the
      # span is not recording, as with the NoopTracer.
      def start_span(name, kind: :internal, attributes: {}, links: [], new_root: false)
        raise ArgumentError, "unknown span kind: #{kind.inspect}" unless Record::KINDS.include?(kind)

        return NOOP_TRACER.start_span(name, new_root: new_root) if Tracing.current_context.suppressed?

        parent = new_root ? nil : Tracing.current_span.context
        parent = nil unless parent&.valid?

        trace_id = parent ? parent.trace_id : @config.id_generator.new_trace_id
        attrs    = Attributes.merge(@attributes.dup, attributes)

        result = @config.sampler.should_sample(
          Sampler::Parameters.new(
            parent_context: parent,
            trace_id:       trace_id,
            name:           name.to_s,
            kind:           kind,
            attributes:     attrs
          )
        )

        context = SpanContext.new(
          trace_id:    trace_id,
          span_id:     @config.id_generator.new_span_id,
          trace_flags: trace_flags(parent, result.sampled?),
          trace_state: result.trace_state
        )

        return NonRecordingSpan.new(context) unless result.recording?

        RecordingSpan.new(
          @config,
          name:       name.to_s,
          kind:       kind,
          context:    context,
          parent:     parent,
          start_time: @config.clock.now,
          attributes: Attributes.merge(attrs, result.attributes),
          links:      build_links(links),
          scope:      @scope
        )
      end

      protected

      def nest(name, attributes)
        @scope      = [@scope, name.to_s].reject(&:empty?).join('.')
        @attributes = Attributes.merge(@attributes.dup, attributes).freeze
      end

      private

      def trace_flags(parent, sampled)
        flags = parent ? parent.trace_flags : 0

        sampled ? flags | FLAGS_SAMPLED : flags & ~FLAGS_SAMPLED
      end

      def build_links(links)
        links.map do |link|
          Record::Link.new(
            span_context: link.span_context,
            attributes:   Attributes.merge({}, link.attributes).freeze
          ).freeze
        end.freeze
      end
    end

    # A tracer recording nothing. The spans it starts carry the span context
    # of their parent so that the propagation keeps working.
    class NoopTracer
      include InSpan

      def tracer(_name, _attributes = {})
        self
      end

      def start_span(_name, new_root: false, **_opts)
        return NOOP_SPAN if new_root

        NonRecordingSpan.new(Tracing.current_span.context)
      end
    end

    NOOP_TRACER = NoopTracer.new
  end
end
