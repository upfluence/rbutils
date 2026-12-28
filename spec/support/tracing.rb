require 'upfluence/tracing'
require 'upfluence/tracing/testing'

module TracingHelpers
  T0 = Time.utc(2026, 10, 16, 12, 0, 0)

  def tracing_clock
    @tracing_clock ||= Upfluence::Tracing::Testing::Clock.new(T0)
  end

  def tracing_collector
    @tracing_collector ||= Upfluence::Tracing::Collector::Static.new
  end

  # Records every root span: the default sampler only lets the entry points
  # start a trace, which the specs of Tracer and Sampler cover.
  ALWAYS_ON = Upfluence::Tracing::Sampler.parent_based(Upfluence::Tracing::Sampler::ALWAYS_ON)

  def build_tracer(**opts)
    Upfluence::Tracing::Tracer.new(
      sampler:      ALWAYS_ON,
      collector:    tracing_collector,
      id_generator: Upfluence::Tracing::Testing::IDGenerator.new,
      clock:        tracing_clock,
      **opts
    )
  end

  def span_context(trace, span, sampled: true, **opts)
    Upfluence::Tracing::SpanContext.new(
      trace_id:    Upfluence::Tracing::Testing.trace_id(trace),
      span_id:     Upfluence::Tracing::Testing.span_id(span),
      trace_flags: sampled ? Upfluence::Tracing::FLAGS_SAMPLED : 0,
      **opts
    )
  end

  def span_record(**fields)
    Upfluence::Tracing::Record::Span.new(
      kind:       :internal,
      parent:     nil,
      start_time: T0,
      end_time:   T0,
      attributes: {},
      events:     [],
      links:      [],
      status:     Upfluence::Tracing::Record::UNSET_STATUS,
      scope:      '',
      resource:   {},
      **fields
    )
  end
end
