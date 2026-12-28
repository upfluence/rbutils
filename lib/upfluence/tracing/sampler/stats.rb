require 'upfluence/stats'

module Upfluence
  module Tracing
    module Sampler
      # Counts the decisions of the sampler in the
      # tracing_sampling_decisions_total counter, labelled by decision, parent
      # (none, local or remote) and kind of the span. It is registered in the
      # root scope of the stats scope, without its namespace and tags, to have
      # the same name in every application. Wrap the outermost sampler, the
      # one given to the tracer, to count every span.
      class Stats
        def initialize(sampler, scope: Upfluence::Stats.root_scope)
          @sampler   = sampler
          @decisions = scope.root_scope.scope('tracing').counter_vector(
            'sampling_decisions_total', %i[decision parent kind],
            docstring: 'Sampling decisions of the started spans'
          )

          @mutex    = Mutex.new
          @counters = {}
        end

        def should_sample(params)
          @sampler.should_sample(params).tap do |result|
            counter(result.decision, parent_type(params.parent_context), params.kind).inc
          end
        end

        private

        def counter(decision, parent, kind)
          @mutex.synchronize do
            @counters[[decision, parent, kind]] ||= @decisions.with_labels(
              decision: decision, parent: parent, kind: kind
            )
          end
        end

        def parent_type(parent)
          return :none if parent.nil? || !parent.valid?

          parent.remote? ? :remote : :local
        end
      end
    end
  end
end
