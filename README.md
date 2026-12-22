# Glasgow [![Hex Version](https://img.shields.io/hexpm/v/glasgow.svg)](https://hex.pm/packages/glasgow) [![Hex Docs](https://img.shields.io/badge/docs-hexpm-blue.svg)](https://hexdocs.pm/glasgow/)

An Elixir logger handler for sending logs to [`Grafana Loki`](https://github.com/grafana/loki).

## Installation

The package can be installed by adding `glasgow` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:glasgow, "~> 0.2.1"}
  ]
end
```
 
## Configuration

Example of a basic configuration for `config.exs` or `runtime.exs`:

```elixir
config :my_app, :logger, [
  {:handler, :glasgow, Glasgow,
   %{
     config: %{
       level: :info,
       url: System.get_env("URL", "http://localhost:3100"),
       labels: [
         {"service_name", "service_1"},
         {"env", "env_1"}
       ]
     },
     formatter: Logger.Formatter.new()
   }}
]
```

Once defined, the handler can be explicitly attached with `add_handlers/1`.

For example, in your `Application.start/2`:
```elixir
  @impl true
  def start(_type, _args) do
    ...

    :ok = Logger.add_handlers(:my_app)

    ...

    Supervisor.start_link(children, opts)
  end
```

#### Advanced Configuration
Elixir `Logger` handlers can be configured with [`filters`](https://hexdocs.pm/logger/Logger.html#module-filtering) and `metadata` to provide control and context.

```elixir
config :my_app, :logger, [
  {:handler, :glasgow, Glasgow,
   %{
     config: %{
       level: :info,
       url: System.get_env("URL", "http://localhost:3100"),
       labels: [
         {"service_name", "service_1"},
         {"env", "env_1"}
       ],
       metadata: [:my_metadata_key]
     },
     formatter: Logger.Formatter.new(),
     filters: [filter_name: {&MyModule.filter/2, []}]
   }}
]
```

## Usage

Once the handler has been configured and attached, logs can be sent to Loki using the standard `Logger` module.

```elixir
Logger.info("Hello, world!")
```

The library also provides a `send/4` function for sending messages directly and bypass the `Logger`.

```elixir
Glasgow.send("http://localhost:3100", [{"label1","value1"}], "message", DateTime.utc_now())
```


## Requirements
The library requires the `Rust` toolchain because it depends on [`Snappyrex`](https://github.com/c2bw/snappyrex) for Snappy compression.


## Delivery and backpressure

Each handler has its own in-memory queue. The caller waits for queue admission.
Formatting, compression, HTTP requests and retries run in supervised workers.
Use at least one stream label. Names must match `[a-zA-Z_][a-zA-Z0-9_]*` and be unique.
Glasgow escapes label values and sorts each batch by timestamp.

| Handler config | Default | Behavior |
| --- | --- | --- |
| `batch_size` | 100 | Maximum entries per request. Set to 1 for immediate dispatch. |
| `flush_interval` | 1,000 ms | Dispatch a partial batch when a worker is available. |
| `max_buffer_size` | 10,000 | Maximum queued events, excluding batches already in flight. |
| `max_concurrency` | 1 | Concurrent requests per handler. Larger values can reorder batches. |
| `overflow` | `:drop_oldest` | Evict the oldest waiting event or use `:drop_newest` to discard the incoming event. |
| `max_retries` | 3 | Retry transient POST failures with exponential backoff and jitter. Set to 0 to disable retries. |
| `on_failure` | `nil` | After the last attempt, print a summary to stderr or call a two-argument function with the list of formatted protobuf entries and `{:error, status, reason}`. |

A lost acknowledgement can cause duplicate deliveries. Process crashes, overflow and
shutdown timeouts can lose events. The queue is volatile. Handler removal and normal
application shutdown allow up to 15 seconds per buffer to finish delivery.

Use `Glasgow.flush()` for the default handler or `Glasgow.flush(:my_handler, 30_000)`
to wait for previously accepted work. The timeout is in milliseconds. A return value
of `:ok` means processing finished. Check delivery outcomes separately.

Attach Telemetry handlers to these events. Durations use native time units.

* `[:glasgow, :push]` reports `count` and `duration` with `handler` and final `status`.
  Success is 204. Transport errors use 500.
* `[:glasgow, :drop]` reports `count` with `handler` and `reason` such as
  `:drop_oldest`, `:drop_newest`, `:format`, `:worker_exit` or `:unavailable`.

Keep callbacks short. Avoid calling `flush` from delivery callbacks.

## HTTP and metadata options

The following example shows optional fields for the nested handler `config` in
`runtime.exs`. Use HTTPS for credentials. Treat handler configuration as sensitive.

```elixir
%{
  url: "https://logs.example.com",
  labels: [{"service_name", "checkout"}],
  org_id: "tenant-1",
  auth: {:bearer, System.fetch_env!("LOKI_TOKEN")},
  headers: [{"X-Source", "orders"}],
  http_options: [receive_timeout: 5_000, pool_timeout: 2_000, connect_options: [timeout: 2_000]],
  structured_metadata: [:request_id]
}
```

`org_id` sets `X-Scope-OrgID`. Basic authentication accepts `{:basic, "user:password"}`.
The allowed Req options are `receive_timeout`, `pool_timeout`, `connect_options`
and `finch`. Push requests do not follow redirects. Synchronous calls accept
`org_id`, `auth`, `headers`, `http_options` and `max_retries` as a fifth argument
to `Glasgow.send/5`. Pass `nil` for the timestamp to use the current time.

`structured_metadata` selects atom keys to store on individual Loki entries.
Enable structured metadata in Loki before using it. Binary values are sent as
strings and other values use `inspect/1`. The separate `metadata` option controls
the text produced by Logger.Formatter. A custom `formatter: {MyFormatter, options}`
receives the original OTP event and unchanged options in `format/2` and must return
chardata.

## Local verification

Run `mix test` for the offline suite. The optional Loki test and benchmark write
synthetic events. Start a disposable local instance and wait for readiness.

```sh
docker run --rm -d --name glasgow-loki -p 127.0.0.1:13101:3100 grafana/loki:3.5.0 \
  -config.file=/etc/loki/local-config.yaml -auth.enabled=true
export LOKI_URL=http://127.0.0.1:13101 LOKI_ORG_ID=glasgow
until curl -fsS "$LOKI_URL/ready"; do sleep 2; done
mix test --include loki
MIX_ENV=test mix run bench/delivery.exs
docker stop glasgow-loki
```

Unset `LOKI_ORG_ID` for single-tenant Loki. Set `COUNT` to change the benchmark
event count from 1,000. It measures elapsed time through flush and counts
successful batches for sizes 1 and 100.
