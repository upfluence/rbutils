module Upfluence
  module Tracing
    # Samplers decide whether a span is recorded and whether it is flagged as
    # sampled for the downstream services. They return one of three
    # decisions: DROP, RECORD_ONLY or RECORD_AND_SAMPLE.
    module Sampler
      DROP              = :drop
      RECORD_ONLY       = :record_only
      RECORD_AND_SAMPLE = :record_and_sample

      # parent_context is nil for root spans.
      Parameters = Struct.new(:parent_context, :trace_id, :name, :kind, :attributes, keyword_init: true)

      Result = Struct.new(:decision, :attributes, :trace_state, keyword_init: true) do
        def recording?
          decision != DROP
        end

        def sampled?
          decision == RECORD_AND_SAMPLE
        end
      end

      class << self
        def result(decision, params)
          Result.new(
            decision:    decision,
            attributes:  {},
            trace_state: params.parent_context&.trace_state || ''
          )
        end

        def ratio(fraction)
          Ratio.new(fraction)
        end

        def parent_based(root, **opts)
          ParentBased.new(root, **opts)
        end

        def entry_point(sampler = ALWAYS_ON, **opts)
          EntryPoint.new(sampler, **opts)
        end
      end

      class Constant
        def initialize(decision)
          @decision = decision
        end

        def should_sample(params)
          Sampler.result(@decision, params)
        end
      end

      ALWAYS_ON  = Constant.new(RECORD_AND_SAMPLE)
      ALWAYS_OFF = Constant.new(DROP)

      # Samples a fraction of the traces. The decision only depends on the
      # trace ID, the same way as the Go library, so that every service takes
      # the same decision. The parent is ignored.
      class Ratio
        def initialize(fraction)
          fraction = 0.0 if fraction.to_f.nan?
          fraction = fraction.to_f.clamp(0.0, 1.0)

          @threshold = (fraction * (1 << 63)).to_i
        end

        def should_sample(params)
          sampled = (params.trace_id[16, 16].to_i(16) >> 1) < @threshold

          Sampler.result(sampled ? RECORD_AND_SAMPLE : DROP, params)
        end
      end

      # Only lets the entry points of a service start a trace: the root spans
      # of the given kinds, server and consumer by default, i.e. the incoming
      # requests and the processing of messages or queued work. The other
      # root spans, e.g. the outgoing calls or the queries of a background
      # thread, are dropped, and so are their children under ParentBased. The
      # decision for the entry points, and for the spans with a parent, is
      # delegated to the sampler.
      class EntryPoint
        DEFAULT_KINDS = %i[server consumer].freeze

        def initialize(sampler = ALWAYS_ON, kinds: DEFAULT_KINDS)
          @sampler = sampler
          @kinds   = kinds.map(&:to_sym).freeze
        end

        def should_sample(params)
          return @sampler.should_sample(params) if entry_point?(params)

          Sampler.result(DROP, params)
        end

        private

        def entry_point?(params)
          params.parent_context&.valid? || @kinds.include?(params.kind)
        end
      end

      # Follows the decision of the parent, and delegates to root for the
      # root spans. Each of the four parent cases can be overridden.
      class ParentBased
        def initialize(root, remote_sampled: ALWAYS_ON, remote_not_sampled: ALWAYS_OFF,
                       local_sampled: ALWAYS_ON, local_not_sampled: ALWAYS_OFF)
          @root               = root
          @remote_sampled     = remote_sampled
          @remote_not_sampled = remote_not_sampled
          @local_sampled      = local_sampled
          @local_not_sampled  = local_not_sampled
        end

        def should_sample(params)
          delegate(params.parent_context).should_sample(params)
        end

        private

        def delegate(parent)
          return @root if parent.nil? || !parent.valid?

          if parent.remote?
            parent.sampled? ? @remote_sampled : @remote_not_sampled
          else
            parent.sampled? ? @local_sampled : @local_not_sampled
          end
        end
      end
    end
  end
end
