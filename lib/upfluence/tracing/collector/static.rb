module Upfluence
  module Tracing
    module Collector
      # Keeps the spans in memory, for specs. The spans are sorted by start
      # time, name and span ID so that they can be asserted as a whole.
      class Static
        def initialize
          @mutex = Mutex.new
          @spans = []
        end

        def collect(span)
          @mutex.synchronize { @spans << span }
        end

        def close; end

        def spans
          @mutex.synchronize { @spans.dup }.each_with_index.sort_by do |span, i|
            [span.start_time, span.name, span.span_context.span_id, i]
          end.map(&:first)
        end

        def reset
          @mutex.synchronize { @spans.clear }
        end
      end
    end
  end
end
