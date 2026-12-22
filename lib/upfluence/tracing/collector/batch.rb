require 'upfluence/context'
require 'upfluence/logger'
require 'upfluence/stats'
require 'upfluence/tracing/context'

module Upfluence
  module Tracing
    module Collector
      # Turns an exporter receiving batches of spans into a collector, for the
      # backends exporting the spans over the network. collect only appends
      # the span to a bounded queue; a background thread exports the queued
      # spans, either when a full batch is available, by number of spans or
      # by payload size, or when the oldest queued span has waited long
      # enough.
      #
      # The exporter responds to export(spans), called by a single thread at
      # a time, within Tracing.suppress so that its own requests are not
      # traced, and with an Upfluence.context deadline of Policy#timeout. It
      # may respond to close. The spans can be retained but are frozen.
      #
      # The thread is started on the first collected span, and again in a
      # forked process, which drops the spans queued by its parent: the
      # parent exports them.
      class Batch
        class QueueFullError < StandardError; end

        # When spans are exported. The nil, zero and negative fields take the
        # value of DEFAULT_POLICY.
        #
        # max_spans: the maximum number of spans of a batch. A batch is
        #   exported as soon as this many spans are queued.
        # max_bytes: the maximum payload size of a batch, as estimated by
        #   the sizer. A batch is exported as soon as this many bytes are
        #   queued, and a span is never added to a batch that it would make
        #   exceed it, unless it is larger on its own, in which case it is
        #   exported alone. It is ignored without a sizer.
        # max_queue: the maximum number of queued spans, at least max_spans.
        #   Spans collected while the queue is full are dropped.
        # flush_after: the maximum age, in seconds, of the oldest queued
        #   span: once it has waited this long, the queued spans are
        #   exported even if the batch is not full.
        # timeout: the deadline, in seconds, of each export.
        Policy = Struct.new(:max_spans, :max_bytes, :max_queue, :flush_after, :timeout, keyword_init: true) do
          def with_defaults
            policy = Policy.new(**DEFAULT_POLICY.to_h.merge(to_h.select { |_, value| value&.positive? }))
            policy.max_queue = [policy.max_queue, policy.max_spans].max

            policy.freeze
          end
        end

        DEFAULT_POLICY = Policy.new(
          max_spans:   512,
          max_bytes:   4 * 1024 * 1024,
          max_queue:   2048,
          flush_after: 5,
          timeout:     30
        ).freeze

        DEFAULT_ERROR_HANDLER = lambda do |error|
          Upfluence.logger.warn("tracing: batch collector: #{error.class}: #{error.message}")
        end

        Entry = Struct.new(:span, :bytes, :at)

        # The metrics only known by the queue, the ones of the exports are
        # recorded by InstrumentedExporter.
        class QueueMetrics
          attr_reader :queued, :full, :closed

          def initialize(scope)
            dropped = Batch.dropped_counter(scope)

            @queued = scope.gauge('queued_spans', docstring: 'Spans waiting to be exported')
            @full   = dropped.with_labels(reason: :queue_full)
            @closed = dropped.with_labels(reason: :closed)
          end
        end

        class InstrumentedExporter
          def initialize(exporter, scope)
            @exporter   = exporter
            @instrument = Upfluence::Stats::Instrument.new(scope, 'export', track_started: false)
            @exported   = scope.counter('exported_spans_total', docstring: 'Spans exported without an error')
            @failed     = Batch.dropped_counter(scope).with_labels(reason: :export_failed)
          end

          def export(spans)
            @instrument.exec { @exporter.export(spans) }
            @exported.add(spans.length)
          rescue StandardError
            @failed.add(spans.length)

            raise
          end

          def close
            @exporter.close if @exporter.respond_to?(:close)
          end
        end

        private_constant :QueueMetrics, :InstrumentedExporter

        def self.dropped_counter(scope)
          scope.counter_vector(
            'dropped_spans_total', %i[reason], docstring: 'Spans lost before or during their export'
          )
        end

        attr_reader :policy

        # The sizer estimates the payload size of a span, it enables
        # Policy#max_bytes; the estimate should not be lower than the actual
        # size. The error handler is called with the errors raised by the
        # exporter and with a QueueFullError when spans were dropped, from
        # the background thread, never from collect.
        #
        # The metrics are registered in the root scope of the stats scope,
        # without its namespace and tags, to have the same names in every
        # application. The name is their collector label: the collectors of an
        # application must have different names, otherwise they overwrite the
        # queued_spans gauge of each other.
        def initialize(exporter, policy: DEFAULT_POLICY, sizer: nil, error_handler: DEFAULT_ERROR_HANDLER,
                       scope: Upfluence::Stats.root_scope, name: 'default')
          scope = scope.root_scope.scope('tracing_batch', collector: name)

          @exporter      = InstrumentedExporter.new(exporter, scope)
          @policy        = policy.with_defaults
          @sizer         = sizer
          @error_handler = error_handler
          @metrics       = QueueMetrics.new(scope)

          @mutex        = Mutex.new
          @cond         = ConditionVariable.new
          @queue        = []
          @queued_bytes = 0
          @dropped      = 0
          @closed       = false
          @pid          = Process.pid
          @thread       = nil
        end

        # Queues the span, or drops it if the queue is full. It never blocks
        # on the exports.
        def collect(span)
          entry = Entry.new(span, @sizer ? @sizer.call(span) : 0, now)

          @mutex.synchronize do
            if @closed
              @metrics.closed.inc

              return
            end

            ensure_running

            if @queue.length >= @policy.max_queue
              @dropped += 1
              @metrics.full.inc

              return
            end

            first = @queue.empty?

            @queue << entry
            @queued_bytes += entry.bytes
            @metrics.queued.update(@queue.length)

            @cond.signal if first || full?
          end

          nil
        end

        # Exports the queued spans, then closes the exporter if it responds to
        # close. The errors are reported to the error handler. Spans
        # collected after close are ignored.
        def close
          thread = @mutex.synchronize do
            return if @closed

            @closed = true
            @cond.broadcast

            @thread if @pid == Process.pid
          end

          thread&.join

          while (batch = @mutex.synchronize { take(all: true) })
            export(batch)
          end

          report_dropped

          @exporter.close

          nil
        rescue StandardError => e
          @error_handler.call(e)

          nil
        end

        private

        def now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        # Starts the thread if it is not running in this process. @mutex
        # must be held.
        def ensure_running
          if @pid != Process.pid
            @pid          = Process.pid
            @queue        = []
            @queued_bytes = 0
            @dropped      = 0
            @thread       = nil
          end

          return if @thread&.alive?

          @thread = ::Thread.new { run }
          @thread.name = 'tracing-batch' if @thread.respond_to?(:name=)
        end

        def run
          loop do
            batch = @mutex.synchronize do
              @cond.wait(@mutex, next_wait) until @closed || ready?

              return if @closed

              take(all: false)
            end

            export(batch)
            report_dropped
          end
        end

        # Whether a batch can be cut regardless of the age of the spans.
        # @mutex must be held.
        def full?
          @queue.length >= @policy.max_spans ||
            (!@sizer.nil? && @queued_bytes >= @policy.max_bytes)
        end

        def ready?
          !@queue.empty? && (full? || now - @queue.first.at >= @policy.flush_after)
        end

        # How long until the oldest queued span reaches flush_after, forever
        # if the queue is empty.
        def next_wait
          return nil if @queue.empty?

          [@policy.flush_after - (now - @queue.first.at), 0.001].max
        end

        # Removes a batch from the queue: at most max_spans spans and, with a
        # sizer, max_bytes bytes unless the first span alone is larger. It
        # returns nil if the queue is empty, or if the batch is not ready and
        # all is not set. @mutex must be held.
        def take(all:)
          return nil if @queue.empty? || !(all || ready?)

          count = 0
          bytes = 0

          while count < @queue.length && count < @policy.max_spans
            size = @queue[count].bytes

            break if @sizer && count.positive? && bytes + size > @policy.max_bytes

            bytes += size
            count += 1
          end

          @queued_bytes -= bytes

          entries = @queue.shift(count)

          @metrics.queued.update(@queue.length)

          entries.map(&:span)
        end

        def export(batch)
          Tracing.suppress do
            Upfluence.context.with_timeout(@policy.timeout, override: true) { @exporter.export(batch) }
          end
        rescue StandardError => e
          @error_handler.call(e)
        end

        def report_dropped
          dropped = @mutex.synchronize { @dropped.tap { @dropped = 0 } }

          return if dropped.zero?

          @error_handler.call(QueueFullError.new("#{dropped} spans dropped"))
        end
      end
    end
  end
end
