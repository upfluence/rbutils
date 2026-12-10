require 'spec_helper'
require 'support/tracing'
require 'upfluence/instrumentation/active_record_instrumenter'

module ActiveRecordInstrumenterSpec
  class Record < ActiveRecord::Base
    self.abstract_class = true

    establish_connection(adapter: 'sqlite3', database: ':memory:', pool: 1, checkout_timeout: 0.05)
  end

  class Widget < Record
    self.table_name = 'widgets'
  end
end

RSpec.describe Upfluence::Instrumentation::ActiveRecordInstrumenter do
  include TracingHelpers

  let(:pool) { ActiveRecordInstrumenterSpec::Record.connection_pool }
  let(:widget) { ActiveRecordInstrumenterSpec::Widget }
  let(:tracer) { build_tracer }
  let(:stats) { Upfluence::Stats::Collector::Static.new }
  let(:install_opts) { {} }

  let(:checkout_attributes) do
    {
      'db.system.name'                 => 'sqlite',
      'db.client.connection.pool.name' => 'primary',
      'db.client.connection.pool.max'  => 1
    }
  end

  around do |example|
    pool.with_connection do |c|
      c.create_table(:widgets, if_not_exists: true) { |t| t.string :name }
      c.execute('DELETE FROM widgets')
      c.execute("INSERT INTO widgets (name) VALUES ('a')")
      widget.load_schema
      # Loads what the first query of a model reads with SCHEMA queries.
      widget.where(name: 'a').to_a
    end

    described_class.install(tracer: tracer, scope: Upfluence::Stats::RootScope.new(stats), **install_opts)

    example.run
  ensure
    described_class.uninstall
  end

  def query_attributes(name, operation, sql, rows)
    {
      'db.operation.name'         => operation,
      'active_record.name'        => name,
      'db.query.text'             => sql,
      'db.system.name'            => 'sqlite',
      'db.namespace'              => ':memory:',
      'db.response.returned_rows' => rows
    }.compact
  end

  def checkouts
    stats.snapshot.histograms.map { |h| [h.name, h.labels, h.count] }
  end

  def timeouts
    stats.snapshot.counters.map { |c| [c.name, c.labels, c.value] }
  end

  it 'traces the checkout then the queries, children of the current span' do
    tracer.in_span('request') { pool.with_connection { widget.where(name: 'a').to_a } }

    expect(tracing_collector.spans).to eq(
      [
        span_record(
          name:         "#{widget.name} Load",
          kind:         :client,
          span_context: span_context(1, 3),
          parent:       span_context(1, 1),
          attributes:   query_attributes(
            "#{widget.name} Load", 'SELECT', 'SELECT "widgets".* FROM "widgets" WHERE "widgets"."name" = ?', 1
          )
        ),
        span_record(
          name:         'db.connection.checkout',
          span_context: span_context(1, 2),
          parent:       span_context(1, 1),
          attributes:   checkout_attributes
        ),
        span_record(name: 'request', span_context: span_context(1, 1))
      ]
    )
    expect(checkouts).to eq([['active_record_pool_checkout_duration_seconds', { pool: 'primary' }, 1]])
    expect(timeouts).to eq([])
  end

  it 'names the unnamed queries after their operation' do
    pool.with_connection { |c| c.execute("/* app */ select 1;\n") }

    expect(tracing_collector.spans.map { |s| [s.name, s.attributes['db.operation.name']] }).to eq(
      [%w[SELECT SELECT], ['db.connection.checkout', nil]]
    )
  end

  it 'records the failing queries' do
    expect { pool.with_connection { |c| c.execute('SELECT * FROM missing') } }.to raise_error(
      ActiveRecord::StatementInvalid
    )

    span = tracing_collector.spans.first

    expect(span.name).to eq('SELECT')
    expect(span.attributes).to eq(query_attributes(nil, 'SELECT', 'SELECT * FROM missing', 0))
    expect(span.events.map { |e| e.attributes['exception.type'] }).to eq(['ActiveRecord::StatementInvalid'])
    expect(span.status.code).to eq(:error)
  end

  it 'does not trace the cached queries' do
    pool.with_connection { widget.cache { 2.times { widget.first } } }

    expect(tracing_collector.spans.map(&:name)).to eq(["#{widget.name} Load", 'db.connection.checkout'])
  end

  it 'traces the SCHEMA queries' do
    pool.with_connection { |c| c.data_source_exists?('widgets') }

    expect(tracing_collector.spans.map { |s| [s.name, s.attributes['active_record.name']] }).to eq(
      [%w[SCHEMA SCHEMA], ['db.connection.checkout', nil]]
    )
  end

  context 'with SCHEMA ignored' do
    let(:install_opts) { { ignore: %w[SCHEMA] } }

    it 'does not trace the SCHEMA queries' do
      pool.with_connection { |c| c.data_source_exists?('widgets') }

      expect(tracing_collector.spans.map(&:name)).to eq(['db.connection.checkout'])
    end
  end

  describe 'connections' do
    # The in-memory database is dropped with its connection, the around
    # hook creates the table again for the next example.
    before do
      described_class.uninstall
      pool.disconnect!
      described_class.install(tracer: tracer, scope: Upfluence::Stats::RootScope.new(stats))
    end

    def connect_spans
      tracing_collector.spans.select { |s| s.name == 'db.connection.connect' }
    end

    it 'traces the connection opened by the first query, under the current span' do
      tracer.in_span('request') { pool.with_connection { |c| c.select_value('SELECT 1') } }

      expect(connect_spans).to eq(
        [
          span_record(
            name:         'db.connection.connect',
            span_context: span_context(1, 4),
            parent:       span_context(1, 1),
            attributes:   checkout_attributes
          )
        ]
      )
    end

    it 'records the failures, the retries being part of the span' do
      attempts = 0

      allow_any_instance_of(ActiveRecord::ConnectionAdapters::SQLite3Adapter).to receive(:reconnect) do
        attempts += 1

        raise ActiveRecord::ConnectionNotEstablished, 'unreachable'
      end

      expect { pool.with_connection { |c| c.select_value('SELECT 1') } }.to raise_error(
        ActiveRecord::ConnectionNotEstablished
      )

      expect(attempts).to be > 1
      expect(connect_spans.map { |s| [s.status, s.events.map { |e| e.attributes['exception.type'] }] }).to eq(
        [
          [
            Upfluence::Tracing::Record::Status.new(code: :error, description: 'unreachable'),
            ['ActiveRecord::ConnectionNotEstablished']
          ]
        ]
      )
    end
  end

  context 'with custom ignored names and without the SQL' do
    let(:install_opts) { { include_sql: false, ignore: %w[SCHEMA TRANSACTION] } }

    it 'uses them' do
      pool.with_connection { widget.create!(name: 'b') }

      expect(tracing_collector.spans.map { |s| [s.name, s.attributes] }).to eq(
        [
          ["#{widget.name} Create", query_attributes("#{widget.name} Create", 'INSERT', nil, 1)],
          ['db.connection.checkout', checkout_attributes]
        ]
      )
    end
  end

  it 'records the checkout timeouts' do
    held    = Queue.new
    release = Queue.new
    holder  = Thread.new do
      pool.with_connection do
        held << true
        release.pop
      end
    end

    held.pop

    expect { pool.with_connection { nil } }.to raise_error(ActiveRecord::ConnectionTimeoutError)

    release << true
    holder.join

    span = tracing_collector.spans.find { |s| s.status.code == :error }

    expect(span.name).to eq('db.connection.checkout')
    expect(span.events.map { |e| e.attributes['exception.type'] }).to eq(['ActiveRecord::ConnectionTimeoutError'])
    expect(checkouts).to eq([['active_record_pool_checkout_duration_seconds', { pool: 'primary' }, 2]])
    expect(timeouts).to eq([['active_record_pool_checkout_timeouts_total', { pool: 'primary' }, 1]])
  end

  context 'with the noop tracer' do
    let(:tracer) { nil }

    it 'records the metrics only' do
      pool.with_connection { widget.first }

      expect(Upfluence::Tracing.tracer).to be(Upfluence::Tracing::NOOP_TRACER)
      expect(tracing_collector.spans).to be_empty
      expect(checkouts).to eq([['active_record_pool_checkout_duration_seconds', { pool: 'primary' }, 1]])
    end
  end

  it 'does nothing once uninstalled' do
    described_class.uninstall

    pool.with_connection { widget.first }

    expect(tracing_collector.spans).to be_empty
    expect(checkouts).to eq([])
  end
end
