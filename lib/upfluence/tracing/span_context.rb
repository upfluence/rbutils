module Upfluence
  module Tracing
    INVALID_TRACE_ID = ('0' * 32).freeze
    INVALID_SPAN_ID  = ('0' * 16).freeze
    FLAGS_SAMPLED    = 0x01

    TRACE_ID_PATTERN = /\A[0-9a-f]{32}\z/.freeze
    SPAN_ID_PATTERN  = /\A[0-9a-f]{16}\z/.freeze

    class << self
      def valid_trace_id?(id)
        id.is_a?(String) && TRACE_ID_PATTERN.match?(id) && id != INVALID_TRACE_ID
      end

      def valid_span_id?(id)
        id.is_a?(String) && SPAN_ID_PATTERN.match?(id) && id != INVALID_SPAN_ID
      end
    end

    # Identifies a span and carries what is propagated to its children: the
    # trace and span IDs as lowercase hexadecimal strings, the W3C trace flags
    # and trace state. Remote is set when it was extracted from an incoming
    # request.
    class SpanContext
      attr_reader :trace_id, :span_id, :trace_flags, :trace_state

      def initialize(trace_id: INVALID_TRACE_ID, span_id: INVALID_SPAN_ID,
                     trace_flags: 0, trace_state: '', remote: false)
        @trace_id    = trace_id.dup.freeze
        @span_id     = span_id.dup.freeze
        @trace_flags = trace_flags
        @trace_state = trace_state.dup.freeze
        @remote      = remote

        freeze
      end

      INVALID = new

      def remote?
        @remote
      end

      def valid?
        Tracing.valid_trace_id?(@trace_id) && Tracing.valid_span_id?(@span_id)
      end

      def sampled?
        @trace_flags & FLAGS_SAMPLED == FLAGS_SAMPLED
      end

      def with_remote
        SpanContext.new(**to_h, remote: true)
      end

      def to_h
        {
          trace_id:    @trace_id,
          span_id:     @span_id,
          trace_flags: @trace_flags,
          trace_state: @trace_state,
          remote:      @remote
        }
      end

      def ==(other)
        other.is_a?(SpanContext) && to_h == other.to_h
      end

      alias eql? ==

      def hash
        to_h.hash
      end

      def inspect
        "#<#{self.class.name} #{to_h.map { |k, v| "#{k}=#{v.inspect}" }.join(' ')}>"
      end
    end

    # Validates W3C tracestate headers. The trace state is kept as a string
    # and passed through untouched to the child spans.
    module TraceState
      MAX_MEMBERS = 32

      KEY_PATTERN = %r{
        \A(?:
          [a-z][a-z0-9_\-*/]{0,255}
          |
          [a-z0-9][a-z0-9_\-*/]{0,240}@[a-z][a-z0-9_\-*/]{0,13}
        )\z
      }x.freeze

      VALUE_PATTERN = /\A[\x20-\x2b\x2d-\x3c\x3e-\x7e]{0,255}[\x21-\x2b\x2d-\x3c\x3e-\x7e]\z/.freeze

      class << self
        # Returns the normalized trace state, without optional whitespaces
        # and empty members, or an empty string if the header is invalid.
        def parse(header)
          return '' if header.nil?

          members = header.split(',').map(&:strip).reject(&:empty?)

          return '' if members.length > MAX_MEMBERS

          keys = members.map do |member|
            key, value = member.split('=', 2)

            return '' unless KEY_PATTERN.match?(key) && VALUE_PATTERN.match?(value.to_s)

            key
          end

          return '' if keys.uniq.length != keys.length

          members.join(',')
        end
      end
    end
  end
end
