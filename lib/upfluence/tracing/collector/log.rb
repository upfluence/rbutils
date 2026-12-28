require 'upfluence/logger'
require 'upfluence/tracing/log_fields'

module Upfluence
  module Tracing
    module Collector
      # Writes each finished span as a log line. It is meant for development
      # and for checking an instrumentation without a tracing backend.
      # Events, links and the resource are not logged.
      class Log
        def initialize(logger: Upfluence.logger, level: :debug)
          @logger = logger
          @level  = level
        end

        def collect(span)
          @logger.public_send(@level) do
            "span #{span.name.inspect} finished #{LogFields.format(fields(span))}"
          end
        end

        def close; end

        private

        def fields(span)
          fields = {
            'tracing.name'     => span.name,
            'tracing.trace_id' => span.span_context.trace_id,
            'tracing.span_id'  => span.span_context.span_id
          }

          fields['tracing.parent_span_id'] = span.parent.span_id if span.parent
          fields['tracing.kind']           = span.kind
          fields['tracing.status']         = span.status.code

          if span.status.description && !span.status.description.empty?
            fields['tracing.status_description'] = span.status.description
          end

          fields['tracing.duration'] = format('%.6fs', span.duration)
          fields['tracing.scope']    = span.scope unless span.scope.empty?

          span.attributes.each { |k, v| fields["tracing.attributes.#{k}"] = v }

          fields
        end
      end
    end
  end
end
