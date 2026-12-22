require 'upfluence/tracing/attributes'
require 'upfluence/tracing/span_context'
require 'upfluence/tracing/record'
require 'upfluence/tracing/span'
require 'upfluence/tracing/baggage'
require 'upfluence/tracing/context'
require 'upfluence/tracing/sampler'
require 'upfluence/tracing/sampler/stats'
require 'upfluence/tracing/collector'
require 'upfluence/tracing/collector/static'
require 'upfluence/tracing/collector/stats'
require 'upfluence/tracing/collector/log'
require 'upfluence/tracing/collector/batch'
require 'upfluence/tracing/tracer'
require 'upfluence/tracing/propagation'
require 'upfluence/tracing/log_fields'
require 'upfluence/tracing/http_attributes'

module Upfluence
  module Tracing
    class << self
      attr_writer :tracer

      # The tracer used by the integrations, NOOP_TRACER by default.
      def tracer
        @tracer ||= NOOP_TRACER
      end
    end
  end
end
