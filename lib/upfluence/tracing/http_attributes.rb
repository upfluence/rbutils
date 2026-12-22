module Upfluence
  module Tracing
    # The OpenTelemetry HTTP attributes shared by the HTTP integrations. The
    # query string is never recorded.
    module HTTPAttributes
      METHOD      = 'http.request.method'.freeze
      SCHEME      = 'url.scheme'.freeze
      ADDRESS     = 'server.address'.freeze
      PORT        = 'server.port'.freeze
      PATH        = 'url.path'.freeze
      ROUTE       = 'http.route'.freeze
      STATUS_CODE = 'http.response.status_code'.freeze

      BRACKETED_HOST_PATTERN = /\A\[([^\]]*)\](?::(\d+))?\z/.freeze

      class << self
        # Splits a host header into its host and port, the port is nil when
        # it is missing or invalid.
        def split_host_port(hostport)
          return [nil, nil] if hostport.nil? || hostport.empty?

          match = BRACKETED_HOST_PATTERN.match(hostport)

          return [match[1], match[2]&.to_i] if match
          return [hostport, nil] if hostport.count(':') != 1

          host, port = hostport.split(':', 2)

          [host, /\A\d+\z/.match?(port) ? port.to_i : nil]
        end
      end
    end
  end
end
