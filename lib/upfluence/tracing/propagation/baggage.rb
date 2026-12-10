require 'upfluence/tracing/baggage'
require 'upfluence/tracing/context'

module Upfluence
  module Tracing
    module Propagation
      # Propagates the baggage through the W3C baggage header.
      class Baggage
        HEADER = 'baggage'.freeze

        def inject(carrier, context: Tracing.current_context)
          carrier[HEADER] = context.baggage.to_s unless context.baggage.empty?
        end

        def extract(carrier, context: Tracing.current_context)
          header = carrier[HEADER]

          return context if header.nil? || header.empty?

          context.with_baggage(Tracing::Baggage.parse(header))
        rescue Tracing::Baggage::InvalidBaggageError
          context
        end
      end
    end
  end
end
