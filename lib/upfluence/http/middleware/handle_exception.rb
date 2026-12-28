require 'upfluence/tracing/context'

module Upfluence
  module HTTP
    module Middleware
      class HandleException
        def initialize(app)
          @app = app
        end

        def call(env)
          @app.call(env)
        rescue StandardError, LoadError, SyntaxError => e
          ::Upfluence::Tracing.current_span.record_exception(e)

          [500, {}, ["{\"error\": \"#{e.class.name}\"}"]]
        end
      end
    end
  end
end
