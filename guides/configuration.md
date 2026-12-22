# Configuration

## Attach a handler at startup

In `config/runtime.exs`, replace `:my_app` with the OTP application name from
your Mix project. Use a distinct handler ID for each destination.
Set `LOKI_URL` to your base URL. For the README demo, set it to
`http://127.0.0.1:13101` and set `LOKI_ORG_ID` to `demo`. Leave `LOKI_ORG_ID`
unset for a single-tenant server.

```elixir
import Config

config :my_app, :logger, [
  {:handler, :glasgow, Glasgow,
   %{
     formatter: Logger.Formatter.new(format: "$level $metadata$message"),
     config: %{
       url: System.fetch_env!("LOKI_URL"),
       org_id: System.get_env("LOKI_ORG_ID"),
       labels: [{"service_name", "checkout"}, {"env", "production"}],
       metadata: [:region],
       structured_metadata: [:request_id]
     }
   }}
]
```

Call this once inside your application's `start/2` before starting the supervision tree.

```elixir
:ok = :logger.add_handlers(:my_app)
```

This installs the configured handlers. Skip the manual IEx registration from
the quick start when using this approach. OTP filters belong beside `formatter`
and `config`. The primary Logger level and filters can suppress events before
Glasgow sees them.

## Handler reference

All fields below belong in the nested `config` map. Unknown keys and empty
label lists are rejected. A misspelled field can prevent handler registration.

| Key | Type | Default | Purpose |
| --- | --- | --- | --- |
| `url` | string | required | HTTP(S) base URL. Omit credentials, query, fragment and the `/loki/api/v1/push` suffix. |
| `level` | Logger level | `:info` | Minimum level forwarded by Glasgow. |
| `labels` | list of label pairs | required | Include at least one static or dynamic label. |
| `metadata` | list of atoms or `:all` | `[]` | Keys for the `$metadata` section of Logger.Formatter. |
| `structured_metadata` | list of atoms | `[]` | Keys stored on each entry separately from the line. |
| `batch_size` | positive integer | `100` | Maximum entries per push. Use `1` for immediate dispatch when a worker is free. |
| `flush_interval` | positive integer | `1000` | Partial batch timer in milliseconds, at most 4,294,967,295. |
| `max_buffer_size` | positive integer | `10000` | Waiting events per handler, excluding active batches. |
| `max_concurrency` | positive integer | `1` | Maximum simultaneous batches per handler. |
| `overflow` | atom | `:drop_oldest` | Evict the oldest waiting event or choose `:drop_newest` to reject incoming events. |
| `max_retries` | nonnegative integer | `3` | Additional attempts after transient failures. Zero disables retries. |
| `on_failure` | function of arity 2 or `nil` | `nil` | Handle a failed push after retries. Defaults to a summary on stderr. |
| `org_id` | string or `nil` | `nil` | Sets the `X-Scope-OrgID` tenant header. |
| `auth` | tuple or `nil` | `nil` | `{:basic, "user:password"}` or `{:bearer, token}`. |
| `headers` | list of string pairs | `[]` | Extra HTTP headers such as `[{"X-Source", "orders"}]`. |
| `http_options` | keyword list | `[]` | Options passed to Req, detailed below. |

### Optional delivery controls

| Key | Type | Default | Purpose |
| --- | --- | --- | --- |
| `shutdown_timeout` | positive integer | `15000` | Drain deadline in milliseconds, at most 4,294,967,295. |
| `max_buffer_bytes` | positive integer or `:infinity` | `:infinity` | Estimated bytes of queued events, configuration and formatter options. |
| `max_batch_bytes` | positive integer or `:infinity` | `:infinity` | Maximum uncompressed Protobuf request size. |
| `max_line_bytes` | positive integer or `:infinity` | `:infinity` | Maximum formatted UTF-8 bytes per line. |
| `oversized_line` | `:truncate` or `:drop` | `:truncate` | Trim to a UTF-8 boundary or drop the entry. Built-in JSON always drops oversized entries. |
| `circuit_breaker` | map or `nil` | `nil` | Consecutive failure threshold and cooldown in milliseconds. |
| `tenant_route` | tuple or `nil` | `nil` | Metadata key and allowlisted mapping to tenant IDs. |

Choose limits for your deployment. For example, the following map bounds
buffered data and stops sending after five consecutive failures.

```elixir
%{
  url: "https://logs.example.com",
  labels: [{"service_name", "checkout"}],
  max_buffer_bytes: 50_000_000,
  max_batch_bytes: 1_000_000,
  max_line_bytes: 256_000,
  oversized_line: :drop,
  shutdown_timeout: 20_000,
  circuit_breaker: %{threshold: 5, cooldown: 30_000}
}
```

### HTTP options

Glasgow accepts four Req options. Unset values use the HTTP client's defaults.
Push requests do not follow redirects.

| Option | Value |
| --- | --- |
| `receive_timeout` | Positive integer milliseconds to wait for response data. |
| `pool_timeout` | Positive integer milliseconds to wait for a connection from the pool. |
| `connect_options` | Keyword list, for example `[timeout: 2000]`. |
| `finch` | Atom naming an existing Finch pool. |

Use the same HTTP settings for direct sends. They bypass the handler queue,
formatter, failure callback and handler Telemetry.

```elixir
Glasgow.send(System.fetch_env!("LOKI_URL"), [{"app", "checkout"}], "ready", nil,
  org_id: "tenant-1",
  auth: {:bearer, System.fetch_env!("LOKI_TOKEN")},
  headers: [{"X-Source", "orders"}],
  http_options: [receive_timeout: 5000, pool_timeout: 2000],
  max_retries: 1
)
```

### Grafana Cloud

Find the Loki endpoint and user ID in the [Grafana Cloud portal instructions](https://grafana.com/docs/grafana-cloud/send-data/logs/authenticate-to-query-logs/).
Use a Cloud access policy token with `logs:write` permission for the destination.
Set `LOKI_URL` to the HTTPS base URL. Use these fields in the handler's `config`.

```elixir
%{
  url: System.fetch_env!("LOKI_URL"),
  labels: [{"service_name", "checkout"}],
  auth: {:basic, System.fetch_env!("LOKI_USER_ID") <> ":" <> System.fetch_env!("LOKI_TOKEN")}
}
```

Keep credentials in runtime secrets. Anyone who can inspect the complete handler
configuration can read its credentials. Use `auth` and `org_id` for their respective
headers. Glasgow reserves Authorization, X-Scope-OrgID, Host, Content-Type,
Content-Length and Transfer-Encoding.

## Choose where metadata goes

Keep stream labels stable. Every distinct set of label values identifies a stream.
Label names must be unique and match `[a-zA-Z_][a-zA-Z0-9_]*`. Glasgow escapes values.

With the startup example, this event includes `region` in the text and
`request_id` in Loki structured metadata. Enable structured metadata in Loki first.

```elixir
require Logger
Logger.info("order accepted", region: "eu", request_id: "req-42")
```

Structured keys follow the same naming rule as labels. Missing keys are omitted.
Valid UTF-8 binaries pass through and other values use `inspect/1`.
Select keys explicitly to avoid forwarding sensitive fields.

## Dynamic labels and tenant routing

These optional settings apply to the handler. Direct sends require literal
string label values. The following handler routes by a trusted metadata key
and creates separate streams for each severity and region.

```elixir
%{
  formatter: {Glasgow.JSONFormatter, %{metadata: [:request_id]}},
  config: %{
    url: "https://logs.example.com",
    labels: [
      {"service_name", "checkout"},
      {"severity", {:event, :level}},
      {"region", {:metadata, :region, ["eu", "us"]}}
    ],
    tenant_route: {:team, %{orders: "tenant-a", inventory: "tenant-b"}}
  }
}
```

```elixir
require Logger
Logger.error("payment declined", team: :orders, region: "eu", request_id: "req-42")
```

The event goes to `tenant-a`. Routing overrides `org_id` and drops missing
or unmapped values. Set the routing key from trusted application context.
For separate credentials or URLs, register independent handler IDs and
use OTP filters to restrict which events each receives.

The shorter `{:metadata, :region}` accepts any UTF-8 string. A missing,
invalid or disallowed value drops the event. Prefer the allowlist for a
bounded set of streams. Keep request IDs in metadata. Entries with matching
labels are grouped together, and streams for one tenant can share a request.

The JSON formatter emits `timestamp`, `level`, `message` and a nested `metadata`
object. It uses OTP formatting for the message, including reports. Only keys
selected in the formatter options enter the JSON object. The separate
`structured_metadata` setting continues to work.

## Custom formatters

Glasgow passes the full OTP event and unchanged options to a custom module's
`format/2`. Return chardata. Delegating to Logger.Formatter preserves support for
reports and format strings.

```elixir
defmodule CheckoutFormatter do
  def format(event, %{prefix: prefix}) do
    {module, options} = Logger.Formatter.new(format: "$level $message")
    [prefix, module.format(event, options)]
  end
end
```

Set `formatter: {CheckoutFormatter, %{prefix: "[checkout] "}}` in the outer handler
map. Custom formatters control their own text metadata selection. A formatting
failure drops that event and emits a [drop event](operations.md#telemetry).

## Production options

All the following options are disabled by default. Put them inside the
handler's `config` map. They do not affect synchronous `Glasgow.send` calls.

| Option | Default | Meaning |
| --- | --- | --- |
| `sampling` | `%{}` | Per-level probability of keeping an event, from 0 to 1. Unlisted levels keep all events. |
| `redact` | `[]` | Case-insensitive atom or string keys to mask recursively in metadata and structured messages. |
| `redactor` | `nil` | Function accepting the OTP event and returning a sanitized OTP event. |
| `trace_context` | `nil` | Function accepting the event and returning a map with optional `:trace_id` and `:span_id` keys. |
| `transport` | `nil` | Function accepting a Req request and returning a Req response or error tuple. Defaults to `Req.post/1`. |
| `spool_dir` | `nil` | Absolute, private directory for [disk buffering](operations.md#disk-buffering-and-recovery). |
| `dead_letter` | `false` | Move terminal failures to a separate replay set. Requires `spool_dir`. |

### Redaction, sampling and tracing

Glasgow routes by the original trusted tenant field, then samples and captures
trace context on the calling process. It runs the custom redactor before
masking configured keys. This happens before deriving dynamic labels, formatting
or writing to disk. Keep callbacks fast. Callback errors discard the event and
emit a `:policy` drop to avoid falling back to unsanitized output.

```elixir
defmodule CheckoutLogs do
  def trace(event) do
    Map.take(event.meta, [:trace_id, :span_id])
  end

  def sanitize(%{msg: {:string, line}} = event) do
    text = IO.chardata_to_string(line)
    safe = Regex.replace(~r/token=[^\s&]+/, text, "token=[REDACTED]")
    %{event | msg: {:string, safe}}
  end

  def sanitize(event), do: event
end
```

```elixir
%{
  url: System.fetch_env!("LOKI_URL"),
  labels: [{"app", "checkout"}],
  sampling: %{debug: 0.1, info: 0.5},
  redact: [:password, :authorization, :access_token],
  redactor: &CheckoutLogs.sanitize/1,
  trace_context: &CheckoutLogs.trace/1,
  structured_metadata: [:trace_id, :span_id]
}
```

A tracing adapter can read the current span in `trace_context` and return
its IDs as strings. Put IDs in structured metadata to keep stream counts low.
Key masking handles maps and key-value pairs. Free text, positional format
arguments, static labels and values generated by a formatter require explicit
handling. The example only targets one plain-text token pattern. Other Logger
handlers still receive the original event.

### Changing a running handler

```elixir
:ok = Glasgow.configure(:glasgow, %{batch_size: 50, sampling: %{debug: 0.05}})
```

The patch replaces each named option, including nested maps. Previously
accepted entries retain their original destination and settings. Serialize
concurrent changes in your application and update runtime configuration for
the next restart. Use OTP's handler API to change the formatter.

### Transport integration

Set `transport: &MyTransport.post/1` to wrap delivery. The input is a Req
request with a Snappy-compressed Protobuf body. Return `{:ok, %Req.Response{}}`
or `{:error, exception}`. HTTP 204 indicates success. Delegate to `Req.post/1`
to run Req's authentication and retry steps. A transport that replaces Req
must implement those steps itself. Avoid logging request options or headers.
