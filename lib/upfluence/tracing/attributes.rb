module Upfluence
  module Tracing
    module Attributes
      INT64_RANGE = (-(2**63)..((2**63) - 1)).freeze

      class << self
        # Merges the attributes of src into dst and returns dst. Keys are
        # converted to strings, attributes with an empty key or a nil value
        # are dropped and the last value of a key wins.
        def merge(dst, src)
          src&.each do |key, value|
            key = key.to_s

            next if key.empty? || value.nil?

            dst[key] = normalize(value)
          end

          dst
        end

        # Keeps booleans, integers fitting in 64 bits, floats and strings,
        # and converts any other value to a string.
        def normalize(value)
          case value
          when true, false, Float
            value
          when Integer
            INT64_RANGE.cover?(value) ? value : value.to_s
          when String
            value.frozen? ? value : value.dup.freeze
          when Exception
            value.message
          else
            value.to_s
          end
        end
      end
    end
  end
end
