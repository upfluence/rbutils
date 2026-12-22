require 'spec_helper'
require 'support/tracing'

RSpec.describe Upfluence::Tracing::SpanContext do
  include TracingHelpers

  trace_id = Upfluence::Tracing::Testing.trace_id(1)
  span_id  = Upfluence::Tracing::Testing.span_id(1)

  [
    ['zero value', {}, false, false],
    ['missing span ID', { trace_id: trace_id, trace_flags: 1 }, false, true],
    ['missing trace ID', { span_id: span_id }, false, false],
    ['uppercase IDs', { trace_id: 'A' * 32, span_id: 'B' * 16 }, false, false],
    ['valid not sampled', { trace_id: trace_id, span_id: span_id }, true, false],
    ['valid sampled', { trace_id: trace_id, span_id: span_id, trace_flags: 3 }, true, true]
  ].each do |name, attrs, valid, sampled|
    it name do
      span_context = described_class.new(**attrs)

      expect([span_context.valid?, span_context.sampled?]).to eq([valid, sampled])
    end
  end

  it 'is a frozen value' do
    expect(span_context(1, 2)).to eq(span_context(1, 2))
    expect(span_context(1, 2)).not_to eq(span_context(1, 3))
    expect(span_context(1, 2)).to be_frozen
    expect(span_context(1, 2).with_remote).to eq(span_context(1, 2, remote: true))
  end
end

RSpec.describe Upfluence::Tracing::TraceState do
  members = ->(count) { (0...count).map { |i| "k#{i}=v" }.join(',') }

  [
    ['empty', nil, ''],
    ['single member', 'congo=t61rcWkgMzE', 'congo=t61rcWkgMzE'],
    ['optional whitespaces', "rojo=00f067aa0ba902b7 ,\tcongo=t61rcW,, ", 'rojo=00f067aa0ba902b7,congo=t61rcW'],
    ['multi tenant key', 'fw529a3039@dt=value,1tenant@sys_-*/1=v', 'fw529a3039@dt=value,1tenant@sys_-*/1=v'],
    ['value with inner space', 'foo=bar baz', 'foo=bar baz'],
    ['32 members', members.call(32), members.call(32)],
    ['missing equal sign', 'foo', ''],
    ['empty value', 'foo=', ''],
    ['uppercase key', 'Foo=bar', ''],
    ['simple key starting with a digit', '1foo=bar', ''],
    ['system ID starting with a digit', 'foo@1bar=baz', ''],
    ['system ID too long', 'foo@abcdefghijklmno=baz', ''],
    ['multiple at signs', 'foo@bar@baz=qux', ''],
    ['value with equal sign', 'foo=bar=baz', ''],
    ['value with non printable character', "foo=bar\x01", ''],
    ['duplicate key', 'foo=bar,foo=baz', ''],
    ['too many members', members.call(33), '']
  ].each do |name, header, want|
    it name do
      expect(described_class.parse(header)).to eq(want)
    end
  end
end
