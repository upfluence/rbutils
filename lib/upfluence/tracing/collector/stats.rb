require 'upfluence/stats'
require 'upfluence/tracing/collector'

module Upfluence
  module Tracing
    module Collector
      # Forwards the spans to the collector and counts them in the
      # tracing_spans_collected_total counter. It is registered in the root
      # scope of the stats scope, without its namespace and tags, to have the
      # same name in every application.
      class Stats
        def initialize(collector, scope: Upfluence::Stats.root_scope)
          @collector = collector
          @collected = scope.root_scope.scope('tracing').counter(
            'spans_collected_total', docstring: 'Finished spans handed to the collector'
          )
        end

        def collect(span)
          @collected.inc

          Collector.collect(@collector, span)
        end

        def close
          @collector.close
        end
      end
    end
  end
end
