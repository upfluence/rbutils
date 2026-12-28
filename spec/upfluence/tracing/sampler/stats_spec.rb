require 'spec_helper'
require 'support/tracing'

RSpec.describe Upfluence::Tracing::Sampler::Stats do
  include TracingHelpers

  let(:stats) { Upfluence::Stats::Collector::Static.new }

  [
    ['a dropped root span', :drop, nil, :internal, 'none'],
    ['a recorded child of a local span', :record_only, {}, :client, 'local'],
    ['a sampled child of a remote span', :record_and_sample, { remote: true }, :server, 'remote']
  ].each do |name, decision, parent, kind, parent_label|
    it "counts #{name} and returns the result of the sampler" do
      wrapped = Upfluence::Tracing::Sampler::Constant.new(decision)
      sampler = described_class.new(wrapped, scope: Upfluence::Stats::RootScope.new(stats).scope('app', env: 'test'))
      params  = Upfluence::Tracing::Sampler::Parameters.new(
        parent_context: parent && span_context(1, 1, **parent),
        trace_id:       Upfluence::Tracing::Testing.trace_id(1),
        name:           'foo',
        kind:           kind,
        attributes:     {}
      )

      2.times { expect(sampler.should_sample(params)).to eq(wrapped.should_sample(params)) }

      expect(stats.snapshot.counters.map(&:to_h)).to eq(
        [
          {
            name:   'tracing_sampling_decisions_total',
            labels: { decision: decision.to_s, parent: parent_label, kind: kind.to_s },
            value:  2
          }
        ]
      )
    end
  end
end
