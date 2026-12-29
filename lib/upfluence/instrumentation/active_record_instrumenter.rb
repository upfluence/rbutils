require 'active_record'
require 'active_support/notifications'
require 'upfluence/error_logger'
require 'upfluence/stats'
require 'upfluence/tracing'

module Upfluence
  module Instrumentation
    # Traces and measures the ActiveRecord connection checkouts and queries.
    # Once installed:
    #
    # - every ConnectionPool#checkout gets a db.connection.checkout span,
    #   child of the current span, and its duration is recorded in the
    #   active_record_pool_checkout_duration_seconds{pool} histogram, the
    #   timeouts in active_record_pool_checkout_timeouts_total{pool}. The
    #   duration covers the wait for a free connection, and connecting or
    #   verifying it when the pool has to.
    # - every connection to the database, opened by the first query using a
    #   new connection or when it is lost, gets a db.connection.connect span.
    #   It covers the connection and the setup of the session, and the
    #   lookups of the adapters fetching their credentials when they
    #   connect.
    # - every query gets a client span, child of the current span, named
    #   after the ActiveRecord query name (e.g. "User Load") or the SQL
    #   operation, including the SCHEMA queries loading the columns and the
    #   types of the tables on first use. Cached queries are not traced.
    #
    #   Upfluence::Instrumentation::ActiveRecordInstrumenter.install
    #
    # The database is described by the configuration of the pool. An adapter
    # finding it by itself, e.g. through a service discovery, can implement
    # tracing_attributes: the hash it returns is added to its connection and
    # query spans, over the attributes of the configuration. It is called when
    # the spans finish, once the adapter is connected, for every query. The
    # libraries defining an adapter give its db.system.name, the name of the
    # adapter by default, with register_db_system.
    #
    # Installing it patches ActiveRecord::ConnectionAdapters::ConnectionPool
    # and AbstractAdapter for the whole process.
    module ActiveRecordInstrumenter
      CHECKOUT_SPAN_NAME = 'db.connection.checkout'.freeze
      CONNECT_SPAN_NAME  = 'db.connection.connect'.freeze
      CHECKOUT_BUCKETS   = [0.0005, 0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5].freeze

      # Bulk inserts can make queries very large, their text is truncated.
      MAX_QUERY_TEXT_LENGTH = 2048

      DB_SYSTEMS = {
        'postgresql' => 'postgresql',
        'postgis'    => 'postgresql',
        'mysql2'     => 'mysql',
        'trilogy'    => 'mysql',
        'sqlite3'    => 'sqlite'
      }.freeze

      SYSTEM         = 'db.system.name'.freeze
      NAMESPACE      = 'db.namespace'.freeze
      OPERATION      = 'db.operation.name'.freeze
      QUERY_TEXT     = 'db.query.text'.freeze
      RETURNED_ROWS  = 'db.response.returned_rows'.freeze
      POOL_NAME      = 'db.client.connection.pool.name'.freeze
      POOL_MAX       = 'db.client.connection.pool.max'.freeze
      ADDRESS        = Tracing::HTTPAttributes::ADDRESS
      PORT           = Tracing::HTTPAttributes::PORT
      QUERY_NAME     = 'active_record.name'.freeze
      ASYNC          = 'active_record.async'.freeze

      OPERATION_PATTERN = %r{\A\s*(?:/\*.*?\*/\s*|--[^\n]*\n\s*)*([a-zA-Z]+)}m.freeze

      Config = Struct.new(
        :tracer, :include_sql, :ignore, :checkout_duration, :checkout_timeouts,
        keyword_init: true
      ) do
        def current_tracer
          tracer || Tracing.tracer
        end
      end

      class << self
        attr_reader :config

        # The tracer defaults to Upfluence::Tracing.tracer, read on every
        # call. Set include_sql to false to keep the SQL out of the spans:
        # it holds placeholders for the bound values, but the literals
        # written in the queries, or all the values when prepared statements
        # are disabled. The queries whose name is listed in ignore, e.g.
        # SCHEMA, are not traced.
        def install(tracer: nil, scope: Stats.root_scope, include_sql: true, ignore: [])
          uninstall

          scope = scope.scope('active_record_pool')

          @config = Config.new(
            tracer:            tracer,
            include_sql:       include_sql,
            ignore:            ignore.map(&:to_s).freeze,
            checkout_duration: scope.histogram_vector(
              'checkout_duration_seconds', %i[pool],
              buckets: CHECKOUT_BUCKETS, docstring: 'Duration of the connection checkouts'
            ),
            checkout_timeouts: scope.counter_vector(
              'checkout_timeouts_total', %i[pool], docstring: 'Connection checkouts that timed out'
            )
          ).freeze

          @subscriber = ActiveSupport::Notifications.subscribe('sql.active_record', QuerySubscriber.new(@config))

          pool_class = ::ActiveRecord::ConnectionAdapters::ConnectionPool
          pool_class.prepend(Checkout) unless pool_class <= Checkout

          adapter_class = ::ActiveRecord::ConnectionAdapters::AbstractAdapter
          adapter_class.prepend(Connect) unless adapter_class <= Connect
        end

        # Stops tracing and measuring. The connection pool stays patched but
        # the patch does nothing.
        def uninstall
          ActiveSupport::Notifications.unsubscribe(@subscriber) if @subscriber

          @subscriber = nil
          @config     = nil
        end

        def trace_checkout(config, pool, &block)
          db_config  = pool.db_config
          started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

          config.current_tracer.in_span(CHECKOUT_SPAN_NAME, attributes: pool_attributes(pool), &block)
        rescue ::ActiveRecord::ConnectionTimeoutError
          config.checkout_timeouts.with_labels(pool: db_config.name).inc

          raise
        ensure
          if started_at
            config.checkout_duration.with_labels(pool: db_config.name).record(
              Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
            )
          end
        end

        def trace_connect(config, adapter, &block)
          pool = adapter.respond_to?(:pool) ? adapter.pool : nil

          config.current_tracer.in_span(CONNECT_SPAN_NAME, attributes: pool_attributes(pool)) do |span|
            block.call
          ensure
            record_adapter(span, adapter)
          end
        end

        def pool_attributes(pool)
          db_config = pool.respond_to?(:db_config) ? pool.db_config : nil

          return {} unless db_config

          { SYSTEM => db_system(db_config), POOL_NAME => db_config.name, POOL_MAX => pool.size }
        end

        # An error of the adapter must not fail the query nor the connection.
        def record_adapter(span, adapter)
          return unless span.recording? && adapter.respond_to?(:tracing_attributes)

          span.set_attributes(adapter.tracing_attributes || {})
        rescue StandardError => e
          Upfluence.error_logger.notify(e)
        end

        def db_system(db_config)
          db_systems.fetch(db_config.adapter.to_s, db_config.adapter.to_s)
        end

        # Sets the db.system.name of the databases using the adapter. It can
        # be called before or after install.
        def register_db_system(adapter, system)
          @db_systems = db_systems.merge(adapter.to_s => system.to_s).freeze
        end

        private

        def db_systems
          @db_systems || DB_SYSTEMS
        end
      end

      module Checkout
        def checkout(*args)
          config = ActiveRecordInstrumenter.config

          return super if config.nil?

          ActiveRecordInstrumenter.trace_checkout(config, self) { super }
        end
      end

      # Every connection is opened by reconnect!, from verify! on the first
      # use of an adapter and when the connection is lost. It retries the
      # connection itself, the retries are part of the span.
      module Connect
        def reconnect!(*args, **kwargs)
          config = ActiveRecordInstrumenter.config

          return super if config.nil?

          ActiveRecordInstrumenter.trace_connect(config, self) { super }
        end
      end

      # Starts the query span when the sql.active_record event starts and
      # keeps it in the payload until the event finishes.
      class QuerySubscriber
        SPAN_KEY = :upfluence_tracing_span

        def initialize(config)
          @config = config
        end

        def start(_name, _id, payload)
          return if payload[:cached] || @config.ignore.include?(payload[:name].to_s)

          tracer = @config.current_tracer

          return if tracer.is_a?(Tracing::NoopTracer)

          payload[SPAN_KEY] = tracer.start_span(span_name(payload), kind: :client, attributes: attributes(payload))
        rescue StandardError => e
          Upfluence.error_logger.notify(e)
        end

        def finish(_name, _id, payload)
          span = payload.delete(SPAN_KEY)

          return if span.nil?

          span.set_attributes(RETURNED_ROWS => payload[:row_count])

          # The first query of a connection starts before it is opened.
          ActiveRecordInstrumenter.record_adapter(span, payload[:connection])

          if (error = payload[:exception_object])
            span.record_exception(error)
            span.set_status(:error, error.message)
          end

          span.finish
        rescue StandardError => e
          Upfluence.error_logger.notify(e)
        end

        private

        def span_name(payload)
          name = payload[:name].to_s

          return name unless name.empty? || name == 'SQL'

          operation(payload[:sql]) || 'SQL'
        end

        def operation(sql)
          sql.to_s[OPERATION_PATTERN, 1]&.upcase
        end

        def attributes(payload)
          sql   = payload[:sql].to_s
          attrs = { OPERATION => operation(sql), QUERY_NAME => payload[:name] }

          attrs[QUERY_TEXT] = sql[0, MAX_QUERY_TEXT_LENGTH] if @config.include_sql
          attrs[ASYNC]      = true if payload[:async]

          attrs.merge(connection_attributes(payload[:connection]))
        end

        def connection_attributes(connection)
          db_config = connection.respond_to?(:pool) && connection.pool.respond_to?(:db_config) &&
                      connection.pool.db_config

          return {} unless db_config

          config = db_config.configuration_hash

          {
            SYSTEM    => ActiveRecordInstrumenter.db_system(db_config),
            NAMESPACE => db_config.database,
            ADDRESS   => config[:host],
            PORT      => config[:port]&.to_i
          }
        end
      end
    end
  end
end
