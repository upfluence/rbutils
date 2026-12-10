require 'upfluence/tracing/context'

module Upfluence
  module Tracing
    # Correlates the log lines with the traces, using the same field names
    # as the Go logextractor.
    module LogFields
      TRACE_ID_KEY       = 'tracing.trace_id'.freeze
      SPAN_ID_KEY        = 'tracing.span_id'.freeze
      BAGGAGE_KEY_PREFIX = 'tracing.baggage.'.freeze

      UNQUOTED_PATTERN = /\A[^\s"=]+\z/.freeze

      class << self
        # Returns the identifiers of the current span, if it is valid, and
        # the values of the given baggage keys found in the current baggage.
        def extract(context = Tracing.current_context, baggage_keys: Tracing.log_baggage_keys)
          fields = {}
          span_context = context.span_context

          if span_context.valid?
            fields[TRACE_ID_KEY] = span_context.trace_id
            fields[SPAN_ID_KEY]  = span_context.span_id
          end

          baggage_keys.each do |key|
            value = context.baggage[key]

            fields["#{BAGGAGE_KEY_PREFIX}#{key}"] = value unless value.nil?
          end

          fields
        end

        # Formats the fields as space separated key=value pairs, quoting the
        # values that are empty or hold spaces, quotes or equal signs.
        def format(fields)
          fields.map do |key, value|
            value = value.to_s

            "#{key}=#{UNQUOTED_PATTERN.match?(value) ? value : value.inspect}"
          end.join(' ')
        end
      end
    end

    class << self
      # The baggage keys added to the log lines, nothing by default.
      def log_baggage_keys
        @log_baggage_keys ||= [].freeze
      end

      def log_baggage_keys=(keys)
        @log_baggage_keys = Array(keys).map(&:to_s).freeze
      end
    end
  end
end
