require 'upfluence/tracing/attributes'
require 'upfluence/tracing/collector'
require 'upfluence/tracing/record'
require 'upfluence/tracing/span_context'

module Upfluence
  module Tracing
    # A span recording nothing. It carries a span context so that the
    # propagation keeps working when a span is not sampled.
    class NonRecordingSpan
      attr_reader :context

      def initialize(context = SpanContext::INVALID)
        @context = context

        freeze
      end

      def recording?
        false
      end

      def finish; end
      def name=(_name); end
      def set_attributes(_attributes); end
      def add_event(_name, _attributes = {}); end
      def record_exception(_error, _attributes = {}); end
      def set_status(_code, _description = nil); end
    end

    NOOP_SPAN = NonRecordingSpan.new

    # A span recording what is given to it until it is finished. It is safe
    # for concurrent use, and once finished all the methods but context and
    # recording? do nothing.
    class RecordingSpan
      EXCEPTION_EVENT = 'exception'.freeze

      attr_reader :context

      def initialize(config, name:, kind:, context:, parent:, start_time:,
                     attributes:, links:, scope:)
        @config     = config
        @context    = context
        @mutex      = Mutex.new
        @ended      = false
        @name       = name
        @kind       = kind
        @parent     = parent
        @start_time = start_time
        @attributes = attributes
        @events     = []
        @links      = links
        @status     = Record::UNSET_STATUS
        @scope      = scope
      end

      def recording?
        true
      end

      # Hands the span to the collector. Only the first call has an effect.
      def finish
        record = @mutex.synchronize do
          return if @ended

          @ended = true

          build_record(@config.clock.now)
        end

        Collector.collect(@config.collector, record)
      end

      def name=(name)
        synchronize_unless_ended { @name = name.to_s }
      end

      # Sets attributes on the span, see Attributes.merge.
      def set_attributes(attributes)
        synchronize_unless_ended { Attributes.merge(@attributes, attributes) }
      end

      def add_event(name, attributes = {})
        synchronize_unless_ended do
          @events << Record::Event.new(
            name:       name.to_s,
            time:       @config.clock.now,
            attributes: Attributes.merge({}, attributes).freeze
          ).freeze
        end
      end

      # Adds an exception event. It does not change the status of the span.
      def record_exception(error, attributes = {})
        return if error.nil?

        add_event(
          EXCEPTION_EVENT,
          { 'exception.message' => error.message, 'exception.type' => error.class.name }.merge(attributes)
        )
      end

      # The description is only kept for :error, :unset is ignored and :ok
      # is final.
      def set_status(code, description = nil)
        synchronize_unless_ended do
          next if @status.code == :ok

          case code
          when :error
            @status = Record::Status.new(code: code, description: description&.to_s).freeze
          when :ok
            @status = Record::Status.new(code: code).freeze
          end
        end
      end

      private

      def synchronize_unless_ended
        @mutex.synchronize { yield unless @ended }

        nil
      end

      def build_record(end_time)
        Record::Span.new(
          name:         @name,
          kind:         @kind,
          span_context: @context,
          parent:       @parent,
          start_time:   @start_time,
          end_time:     end_time,
          attributes:   @attributes.freeze,
          events:       @events.freeze,
          links:        @links,
          status:       @status,
          scope:        @scope,
          resource:     @config.resource
        ).freeze
      end
    end
  end
end
