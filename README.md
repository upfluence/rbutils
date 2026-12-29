# Upfluence_Utils

# Description

Upfluence-utils is an utility box for ruby ​​projects. Some important abstractions are:

- Sentry error logger

- Base Api Endpoint

- Middlewares

- Mixins

## Usage

Add in your gemfile the `gem 'upfluence-utils'` and run `bundle install`

### Sentry error logger

Upfluence-utils provides the tool to notify sentry when a ruby error is raised.

It is based on the 'sentry-ruby' sdk, you can check the [documentation](https://docs.sentry.io/platforms/ruby/)..

Upfluence-utils also already provides the [basic configuration](https://docs.sentry.io/platforms/ruby/configuration/options/?original_referrer=https%3A%2F%2Fwww.google.com%2F) [here](https://github.com/upfluence/upfluence_utils/blob/fd9bb88960f7dbe04dc43180489207d2739cb0ff/lib/upfluence/error_logger/sentry.rb#L17) so it works like 'plug and play' and you just have to be aware of the environment variables.

### Base ApiEndpoint

The class APIEndpoint can be inherited from your new endpoint mapped class in you ruby project, so you can take advantage of some resources, like:

- Healthcheck endpoint
- Access token validation
- Request body and serialize json_params
- `respond_with` to easily serialize a body response
- Base errors

You can inherit like:
```ruby
class YourClassEndpoint < Upfluence::Endpoint::ApiEndpoint
end
```

### Middlewares

Provide some utils for http requests, such as:

- Headers builder
- Cors
- Prometheus logger
- Base Exceptions

### Stats

A Ruby port of [upfluence/stats](https://github.com/upfluence/stats): metrics
are created from scopes, which carry a namespace and a set of tags inherited by
their children.

```ruby
scope = Upfluence::Stats.root_scope # backed by Prometheus::Client.registry

db    = scope.scope('database', service: 'user-api')
redis = db.scope('redis', cluster: 'cache-01')

redis.counter('queries_total').inc # database_redis_queries_total{service,cluster}
redis.counter_vector('errors_total', %w[kind]).with_labels(kind: 'timeout').add(2)
scope.gauge('active_connections').update(42)
scope.histogram('latency_seconds', buckets: [0.01, 0.1, 1]).record(0.12)

Upfluence::Stats::Timer.new(scope, 'op').time { work } # op_seconds
Upfluence::Stats::Instrument.new(scope, 'job').exec { work }
# job_started_total, job_total{status}, job_duration_seconds
```

Use `Upfluence::Stats::RootScope.new(collector)` to build a root scope on a
custom collector (`Collector::Prometheus.new(registry)` or
`Collector::Static.new` for specs), and `Upfluence::Stats::NOOP_SCOPE` to
disable metrics.

### Tracing

A light Ruby port of [upfluence/tracing](https://github.com/upfluence/tracing),
compatible with the Go services: same span model, W3C `traceparent`,
`tracestate` and `baggage` propagation, and the same trace-ID ratio sampling,
so a trace keeps its sampling decision across Go and Ruby services.

```ruby
Upfluence::Tracing.tracer = Upfluence::Tracing::Tracer.new(
  collector: collector, # provided by a backend
  resource:  { 'service.name' => 'user-api' },
  sampler:   Upfluence::Tracing::Sampler.parent_based(
    Upfluence::Tracing::Sampler.entry_point(Upfluence::Tracing::Sampler.ratio(0.1))
  )
)

tracer = Upfluence::Tracing.tracer.tracer('shopify', provider: 'shopify') # Span#scope == 'shopify'

tracer.in_span('fetch_orders', kind: :client, attributes: { 'shop.id' => 42 }) do |span|
  orders = fetch_orders

  span.set_attributes('orders.count' => orders.size)
end
```

`in_span` makes the span current, so spans started in the block are its
children, and finishes it when the block returns. An exception raised by the
block is recorded on the span, whose status is set to `:error`, and raised
again. `start_span` returns a span the caller must `finish`.

Only the entry points of a service start a trace by default: the root spans
of kind `:server` or `:consumer`, i.e. the incoming requests and the
processing of messages or queued work. The other root spans, e.g. the calls
and queries made by a background thread, are not recorded, and neither are
their children nor the services they call. Give a background job a trace by
starting each iteration as a consumer span, as OpenTelemetry does for the
processing of messages:

```ruby
tracer.in_span('crm.forwarder.flush', kind: :consumer) { flush }
```

`Sampler.entry_point(sampler, kinds: %i[server consumer])` applies this rule
and delegates the decision for the entry points to `sampler`;
`Tracer::DEFAULT_SAMPLER` is `Sampler.parent_based(Sampler.entry_point)`.

Spans take `set_attributes`, `add_event`, `record_exception`,
`set_status(:error | :ok, description)` and `name=`. Attribute keys are
strings, values are booleans, integers, floats or strings (other values are
converted to strings, `nil` drops the attribute). Use `recording?` to skip
computing expensive attributes.

The current span and baggage are fiber-local, and are given to the threads
created with `Upfluence::Thread`:

```ruby
baggage = Upfluence::Tracing.current_baggage.set('tenant', 'acme')

Upfluence::Tracing.with_baggage(baggage) { Upfluence::Thread.new { work }.join }

Upfluence::Tracing.current_span.context.trace_id
```

`Upfluence::Tracing::Propagation::DEFAULT` injects the current span context and
baggage in, and extracts them from, a carrier: any object responding to `[]`
and `[]=` with lowercase header names (a `Hash`, a `Net::HTTP` request or a
`Propagation::RackEnvCarrier`).

`Upfluence::HTTP::Server` traces the incoming requests with
`Middleware::Tracing` (the `tracer:` option defaults to
`Upfluence::Tracing.tracer`): it continues the trace of the request headers,
makes the extracted baggage current and names the span after the resolved
route, e.g. `GET /users/:id`. `/healthcheck` and `/metrics` are not traced.

When the request carries no valid trace context, the ID of the trace started for
it is returned in the `x-upfluence-trace-id` response header, so that clients can
report it. It is returned for the traces that are not sampled too: these can't be
found in the tracing backend, but the Sentry events are tagged with the same ID.
Browsers only let cross-origin scripts read it if the response lists it in
`Access-Control-Expose-Headers`. The `response_header:` option of the middleware
renames the header, or removes it when `nil`.

Outgoing `Net::HTTP` requests are traced, and carry the trace context and
baggage headers, once installed:

```ruby
Upfluence::Instrumentation::NetHTTPInstrumenter.install(filter: ->(http, req) { http.address != 'localhost' })
```

ActiveRecord connection checkouts and queries are traced and measured once
installed:

```ruby
Upfluence::Instrumentation::ActiveRecordInstrumenter.install(
  include_sql: true,          # db.query.text
  ignore:      []             # query names not traced, e.g. SCHEMA; cached queries never are
)
```

```
GET /users/:id                 server
├─ db.connection.checkout      internal  wait for a free connection
├─ db.connection.connect       internal  open the connection, on its first use or when it was lost
├─ SCHEMA                      client    load the columns of users, on first use
├─ User Load                   client    SELECT "users".* FROM "users" WHERE ...
└─ Order Load                  client
```

Each checkout is also recorded in the
`active_record_pool_checkout_duration_seconds{pool}` histogram, and timeouts
in `active_record_pool_checkout_timeouts_total{pool}`, whether or not the
trace is sampled. The query text holds placeholders for the bound values, but
not for the literals written in the queries, nor for any value when prepared
statements are disabled: use `include_sql: false` if that can leak sensitive
data.

The spans describe the database from the configuration of the pool. An adapter
finding its database by itself can implement `tracing_attributes`, the returned
hash is added to its `db.connection.connect` and query spans:

```ruby
def tracing_attributes
  { 'server.address' => @endpoint.address, 'server.port' => @endpoint.port }
end
```

`db.system.name` is the name of the adapter for the ones `rbutils` does not know,
unless the library defining the adapter registers it:

```ruby
Upfluence::Instrumentation::ActiveRecordInstrumenter.register_db_system('my_adapter', 'postgresql')
```

`Upfluence::Pool#pop` is traced as a `pool.get` span, flagged with
`upfluence.pool.waited` when no resource was free; pass `name:` (and
optionally `tracer:`) to the pool options to label it.

Without a tracer, `Upfluence::Tracing.tracer` is `NOOP_TRACER`: nothing is
recorded but incoming trace contexts are still propagated. A collector
implements `collect(record_span)`, which must not block and whose errors are
logged rather than raised to the traced code, and `close`;
`Collector::Log` writes the spans to `Upfluence.logger`, `Collector.multi`
fans them out, and specs can use `Collector::Static` with
`Upfluence::Tracing::Testing::IDGenerator` and `Testing::Clock` (require
`upfluence/tracing/testing`) to assert whole `Record::Span` values.

A backend exporting over the network only implements `export(spans)` and
wraps it with `Collector::Batch`, which queues the spans and exports them from
a background thread, restarted in forked processes:

```ruby
collector = Upfluence::Tracing::Collector::Batch.new(
  exporter,
  policy: Upfluence::Tracing::Collector::Batch::Policy.new(max_spans: 256, flush_after: 2),
  sizer:  ->(span) { estimated_bytes(span) } # enables policy.max_bytes
)
```

Exports run within `Upfluence::Tracing.suppress { }`, in which tracers only
start non recording spans and the `Net::HTTP` instrumentation does not add its
headers, so that the requests of the exporter are not traced themselves, neither
here nor by the backend.

The tracer and `Collector::Batch` are measured in `Upfluence::Stats.root_scope`,
with the same metric names as the Go library. Give them a scope of another
collector, or `Upfluence::Stats::NOOP_SCOPE` to disable the metrics, with the
`stats_scope:` option of the tracer and the `scope:` option of
`Collector::Batch`:

```ruby
Upfluence::Tracing::Tracer.new(
  collector:   Upfluence::Tracing::Collector::Batch.new(exporter, scope: scope),
  stats_scope: scope
)
```

The tracer wraps its sampler and its collector with `Sampler::Stats` and
`Collector::Stats`. These can be used on their own, e.g. to measure one
collector of several, but not together with the metrics of the tracer: the spans
would be counted twice.

| Metric | Recorded by | Description |
|---|---|---|
| `tracing_sampling_decisions_total{decision,parent,kind}` | `Sampler::Stats` | Spans started, dropped ones included. `decision` is `drop`, `record_only` or `record_and_sample`, `parent` is `none`, `local` or `remote`. |
| `tracing_spans_collected_total` | `Collector::Stats` | Finished spans handed to the collector. |
| `tracing_batch_exported_spans_total{collector}` | `Collector::Batch` | Spans exported without an error. |
| `tracing_batch_dropped_spans_total{collector,reason}` | `Collector::Batch` | Spans lost. `reason` is `queue_full`, `export_failed` or `closed`, for the spans collected after `close`. |
| `tracing_batch_queued_spans{collector}` | `Collector::Batch` | Spans waiting to be exported. |
| `tracing_batch_export_total{collector,status}` | `Collector::Batch` | Calls to the exporter. `status` is `success` or `failed`. |
| `tracing_batch_export_duration_seconds{collector}` | `Collector::Batch` | Duration of these calls. |

To get the sampling rate of the traces started by a service, only look at the
`server` and `consumer` spans whose `parent` is `none`: the default sampler
drops the other root spans.

The metrics are registered in the root scope of the given scope, without its
namespace and tags, so that they have the same names in every application.

The `collector` label is the `name:` option of `Collector::Batch`, `default`
otherwise. Give each batch collector of an application its own name, or they
overwrite the `tracing_batch_queued_spans` of each other.

### Mixins

Based on the concept of [mixins](https://en.wikipedia.org/wiki/Mixin#:~:text=at%20the%20time.-,Definition,mixed%20in%20with%20other%20classes.), these classes provide some good tools, like:

- Pagination
- StrongParameters (class to validate params received/sent on endpoint)

you can use mixins from upfluence-utils like:

```ruby
    class YourClassEndpoint < AuthorizedEndpoint
      include Upfluence::Mixin::Pagination
      include Upfluence::Mixin::StrongParameters
    end
```

#### Pagination

For pagination, you can be inspired on this example:

```http
[GET] /my_entity/?per_page=1&page=1
```

```ruby
get '/' do
  respond_with_pagination(
    payload:         my_entity_paginated, # this should return the paginated model, you can use active record methods to do that
    each_serializer: MyEntity::MyEntitySerializer, # serializer related to the model
    except:          %i[field], # some entity related you want to ignore on serialization
    root:            'my_entity'
  )
end
```

#### StrongParams

For StrongParams mixin, you can be inspired like this example how to permit only some specific fields on POST request:

```ruby
def create_params
  json_params.require(:my_entity).permit(
    :entity_name,
    :entity_number
  )
end
```
