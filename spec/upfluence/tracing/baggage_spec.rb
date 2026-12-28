require 'spec_helper'
require 'upfluence/tracing'

RSpec.describe Upfluence::Tracing::Baggage do
  let(:member) { described_class::Member }
  let(:property) { described_class::Property }

  describe '.parse' do
    it 'parses members, properties and percent-encoded values' do
      baggage = described_class.parse(' tenant = acme ; region=eu ;flag , user=J%C3%B6rg%20M,tenant=other')

      expect(baggage.members).to eq(
        [
          member.new(
            key:        'tenant',
            value:      'other',
            properties: []
          ),
          member.new(key: 'user', value: 'Jörg M', properties: [])
        ]
      )
    end

    it 'keeps the properties' do
      expect(described_class.parse('tenant=acme;region=eu;flag').member('tenant')).to eq(
        member.new(
          key:        'tenant',
          value:      'acme',
          properties: [property.new(key: 'region', value: 'eu'), property.new(key: 'flag', value: nil)]
        )
      )
    end

    [
      ['missing value', 'tenant'],
      ['empty member', ';'],
      ['empty member among valid ones', 'tenant=acme, ; ,region=eu'],
      ['empty member with a property', ';flag'],
      ['invalid key', 'ten ant=acme'],
      ['invalid percent encoding', 'tenant=%G1'],
      ['truncated percent encoding', 'tenant=%4'],
      ['invalid character', 'tenant=a"b'],
      ['invalid UTF-8', 'tenant=%FF'],
      ['too large', "tenant=#{'a' * 4096}"],
      ['too many members', (0..180).map { |i| "k#{i}=v" }.join(',')]
    ].each do |name, header|
      it "rejects #{name}" do
        expect { described_class.parse(header) }.to raise_error(described_class::InvalidBaggageError)
      end
    end
  end

  describe '#set' do
    it 'returns a new baggage, replacing the existing member in place' do
      original = described_class.parse('a=1,b=2')
      updated  = original.set('a', 'x y', properties: [property.new(key: 'p', value: '1')])

      expect(original.to_s).to eq('a=1,b=2')
      expect(updated.to_s).to eq('a=x%20y;p=1,b=2')
      expect(updated['a']).to eq('x y')
      expect(updated).to be_frozen
    end

    it 'rejects invalid members' do
      expect { described_class::EMPTY.set('in valid', 'x') }.to raise_error(described_class::InvalidBaggageError)
      expect { described_class::EMPTY.set('k', "\xFF".b) }.to raise_error(described_class::InvalidBaggageError)
    end

    it 'rejects members exceeding the limits' do
      expect { described_class::EMPTY.set('k', 'a' * 4096) }.to raise_error(described_class::InvalidBaggageError)
    end
  end

  describe '#delete' do
    it 'returns a new baggage without the member' do
      original = described_class.parse('a=1,b=2')

      expect(original.delete('a').to_s).to eq('b=2')
      expect(original.delete('missing')).to be(original)
      expect(original.size).to eq(2)
    end
  end

  it 'round trips through its string representation' do
    baggage = described_class::EMPTY.set('user', 'Jörg, "M"').set('tenant', 'acme')

    expect(described_class.parse(baggage.to_s)).to eq(baggage)
    expect(baggage.to_s).to eq('user=J%C3%B6rg%2C%20%22M%22,tenant=acme')
  end
end
