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

All fields below belong in the nested `config` map.

| Key | Type | Default | Purpose |
| --- | --- | --- | --- |
| `url` | string | required | HTTP(S) base URL. Omit credentials, query, fragment and the `/loki/api/v1/push` suffix. |
| `level` | Logger level | `:info` | Minimum level forwarded by Glasgow. |
| `labels` | list of string pairs | `[]` | Supply at least one stream label for Loki. |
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
