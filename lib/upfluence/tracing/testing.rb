require 'upfluence/tracing/collector/static'

module Upfluence
  module Tracing
    # Helpers to assert whole spans in specs, along with Collector::Static.
    module Testing
      class << self
        def trace_id(n)
          format('%032x', n)
        end

        def span_id(n)
          format('%016x', n)
        end
      end

      # Generates sequential IDs, starting at 1.
      class IDGenerator
        def initialize
          @mutex  = Mutex.new
          @traces = 0
          @spans  = 0
        end

        def new_trace_id
          Testing.trace_id(@mutex.synchronize { @traces += 1 })
        end

        def new_span_id
          Testing.span_id(@mutex.synchronize { @spans += 1 })
        end
      end

      # A clock only moving when told to.
      class Clock
        def initialize(now)
          @mutex = Mutex.new
          @now   = now
        end

        def now
          @mutex.synchronize { @now }
        end

        def advance(seconds)
          @mutex.synchronize { @now += seconds }
        end

        def set(now)
          @mutex.synchronize { @now = now }
        end
      end
    end
  end
end
