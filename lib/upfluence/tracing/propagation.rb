require 'upfluence/tracing/context'
require 'upfluence/tracing/propagation/baggage'
require 'upfluence/tracing/propagation/trace_context'

module Upfluence
  module Tracing
    # Propagators write the span context and the baggage of a Context to the
    # metadata of an outgoing request with inject, and read them back from an
    # incoming request with extract, which returns a new Context and never
    # fails: invalid headers are ignored.
    #
    # The metadata is accessed through a carrier, any object responding to
    # [] and []= with lowercase header names: a Hash, a Net::HTTP request or
    # a RackEnvCarrier.
    module Propagation
      class Composite
        def initialize(*propagators)
          @propagators = propagators.freeze
        end

        def inject(carrier, context: Tracing.current_context)
          @propagators.each { |p| p.inject(carrier, context: context) }
        end

        def extract(carrier, context: Tracing.current_context)
          @propagators.reduce(context) { |ctx, p| p.extract(carrier, context: ctx) }
        end
      end

      # Reads and writes the headers of a Rack env.
      class RackEnvCarrier
        def initialize(env)
          @env = env
        end

        def [](key)
          @env[env_key(key)]
        end

        def []=(key, value)
          @env[env_key(key)] = value
        end

        private

        def env_key(key)
          "HTTP_#{key.upcase.tr('-', '_')}"
        end
      end

      class << self
        def composite(*propagators)
          propagators.length == 1 ? propagators.first : Composite.new(*propagators)
        end
      end

      DEFAULT = composite(TraceContext.new, Baggage.new)
    end
  end
end
