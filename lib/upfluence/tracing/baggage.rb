module Upfluence
  module Tracing
    # Application data that travels with the request, as per the W3C Baggage
    # specification. A Baggage is immutable: set and delete return a new
    # value. Do not put sensitive data in it, it is sent to every service the
    # request goes through.
    class Baggage
      MAX_MEMBERS = 180
      MAX_BYTES   = 4096

      TOKEN_PATTERN = /\A[A-Za-z0-9!#$%&'*+\-.^_`|~]+\z/.freeze
      UPPER_HEX     = '0123456789ABCDEF'.freeze

      class InvalidBaggageError < ArgumentError; end

      Property = Struct.new(:key, :value, keyword_init: true)
      Member   = Struct.new(:key, :value, :properties, keyword_init: true)

      class << self
        # Parses a baggage header, raises InvalidBaggageError if it is
        # invalid. When a key is repeated, the last value wins.
        def parse(header)
          if header.bytesize > MAX_BYTES
            raise InvalidBaggageError, "baggage larger than #{MAX_BYTES} bytes"
          end

          members = {}

          header.split(',').each do |raw|
            raw = raw.strip

            next if raw.empty?

            member = parse_member(raw)
            members[member.key] = member
          end

          if members.length > MAX_MEMBERS
            raise InvalidBaggageError, "baggage with more than #{MAX_MEMBERS} members"
          end

          new(members)
        end

        def value_octet?(c)
          return c != 0x25 if c.between?(0x23, 0x2b)

          c == 0x21 || c.between?(0x2d, 0x3a) || c.between?(0x3c, 0x5b) || c.between?(0x5d, 0x7e)
        end

        # Builds a frozen member, raises InvalidBaggageError if the keys are
        # not tokens or the values are not valid UTF-8.
        def build_member(key, value, properties = [])
          key = key.to_s

          raise InvalidBaggageError, "invalid key #{key.inspect}" unless TOKEN_PATTERN.match?(key)

          properties = Array(properties).map do |property|
            property_key = property.key.to_s

            unless TOKEN_PATTERN.match?(property_key)
              raise InvalidBaggageError, "invalid property #{property_key.inspect} of #{key.inspect}"
            end

            property_value = property.value.nil? ? nil : utf8(property.value, key)

            Property.new(key: property_key.freeze, value: property_value).freeze
          end

          Member.new(key: key.freeze, value: utf8(value, key), properties: properties.freeze).freeze
        end

        private

        def parse_member(raw)
          # Without a limit, split returns no entry at all for ";".
          entry, *raw_properties = raw.split(';', -1)
          key, value = entry.split('=', 2)

          raise InvalidBaggageError, "invalid member #{raw.inspect}" if value.nil?

          properties = raw_properties.map(&:strip).reject(&:empty?).map do |raw_property|
            property_key, property_value = raw_property.split('=', 2)

            Property.new(
              key:   property_key.strip,
              value: property_value && unescape(property_value.strip, raw_property)
            )
          end

          build_member(key.strip, unescape(value.strip, raw), properties)
        end

        def unescape(value, raw)
          bytes = value.b
          out   = String.new(capacity: bytes.bytesize, encoding: Encoding::BINARY)
          i     = 0

          while i < bytes.bytesize
            c = bytes.getbyte(i)

            if c == 0x25 # %
              hex = bytes.byteslice(i + 1, 2)

              raise InvalidBaggageError, "invalid value in #{raw.inspect}" unless hex =~ /\A\h\h\z/

              out << hex.to_i(16)
              i += 3
            elsif value_octet?(c)
              out << c
              i += 1
            else
              raise InvalidBaggageError, "invalid value in #{raw.inspect}"
            end
          end

          out.force_encoding(Encoding::UTF_8)
        end

        def utf8(value, key)
          value = value.to_s
          value = value.dup.force_encoding(Encoding::UTF_8) if value.encoding == Encoding::BINARY
          value = value.encode(Encoding::UTF_8)

          raise InvalidBaggageError, "invalid value for #{key.inspect}" unless value.valid_encoding?

          value.frozen? ? value : value.dup.freeze
        rescue EncodingError
          raise InvalidBaggageError, "invalid value for #{key.inspect}"
        end
      end

      def initialize(members = {})
        @members = members.dup.freeze

        freeze
      end

      EMPTY = new

      # Returns the value of the member, nil if there is none.
      def [](key)
        @members[key.to_s]&.value
      end

      def member(key)
        @members[key.to_s]
      end

      def members
        @members.values
      end

      # Returns a new baggage holding the member. Raises InvalidBaggageError
      # if the member is invalid or if the baggage would exceed the limits of
      # the specification.
      def set(key, value, properties: [])
        member  = self.class.build_member(key, value, properties)
        baggage = self.class.new(@members.merge(member.key => member))

        if baggage.size > MAX_MEMBERS || baggage.to_s.bytesize > MAX_BYTES
          raise InvalidBaggageError, 'baggage limits exceeded'
        end

        baggage
      end

      def delete(key)
        return self unless @members.key?(key.to_s)

        members = @members.dup
        members.delete(key.to_s)

        self.class.new(members)
      end

      def size
        @members.size
      end

      def empty?
        @members.empty?
      end

      def ==(other)
        other.is_a?(Baggage) && members == other.members
      end

      alias eql? ==

      def hash
        members.hash
      end

      def to_s
        @members.values.map do |member|
          entry = "#{member.key}=#{escape(member.value)}"

          member.properties.reduce(entry) do |acc, property|
            next "#{acc};#{property.key}" if property.value.nil? || property.value.empty?

            "#{acc};#{property.key}=#{escape(property.value)}"
          end
        end.join(',')
      end

      private

      def escape(value)
        value.each_byte.with_object(+'') do |c, out|
          if self.class.value_octet?(c)
            out << c
          else
            out << '%' << UPPER_HEX[c >> 4] << UPPER_HEX[c & 0x0f]
          end
        end
      end
    end
  end
end
