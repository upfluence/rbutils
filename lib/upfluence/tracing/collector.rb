module Upfluence
  module Tracing
    # A collector receives the finished spans, as Record::Span values, and
    # is implemented by the tracing backends:
    #
    #   collect(span) is called on the thread that finished the span and
    #   must not block: buffer the spans and export them in the background,
    #   or drop them. The span can be shared with other collectors and is
    #   frozen.
    #
    #   close flushes and releases the resources.
    module Collector
      class Noop
        def collect(_span); end
        def close; end
      end

      NOOP = Noop.new

      # Forwards every span to all the collectors, in order. Closing it
      # closes all of them.
      class Multi
        def initialize(*collectors)
          @collectors = collectors.freeze
        end

        def collect(span)
          @collectors.each { |c| c.collect(span) }
        end

        def close
          errors = @collectors.each_with_object([]) do |c, acc|
            c.close
          rescue StandardError => e
            acc << e
          end

          raise errors.first unless errors.empty?
        end
      end

      class << self
        def multi(*collectors)
          case collectors.length
          when 0 then NOOP
          when 1 then collectors.first
          else Multi.new(*collectors)
          end
        end
      end
    end
  end
end
