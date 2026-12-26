# Operating Glasgow

## Delivery and backpressure

Each handler has its own queue. An accepted event keeps the configuration it
arrived with. A configuration change cannot send queued entries to a new tenant.
Workers format events, sort entries by timestamp within a batch, encode Protobuf,
compress with Snappy and POST to `/loki/api/v1/push`.

A busy worker can delay a partial batch beyond `flush_interval`. With more than
one worker, a later batch may arrive first. By default the queue counts events.
Set `max_buffer_bytes` to additionally estimate the serialized size with
`:erlang.external_size/1` on the logging process. This excludes running batches,
ETS overhead and temporary allocations. It is not a VM memory ceiling.
A single item larger than the budget is dropped. A worker splits large
requests until they fit `max_batch_bytes` and drops any entry that cannot
fit alone. Each part has its own delivery result.

For example, at 500 events per second with all workers stalled, an empty
10,000-event queue fills in about 20 seconds. Choose `:drop_oldest` to retain
recent context or `:drop_newest` to preserve the start of an incident.

### Retries and final failures

Req retries transient transport errors and HTTP 408, 429, 500, 502, 503 and 504.
The default allows three retries after the first attempt. Glasgow supplies a
randomized exponential delay capped at 6.4 seconds. A server's Retry-After
header can extend the wait. A lost response can result in duplicate entries.

To handle terminal failures, set `on_failure: &DeliveryFailures.handle/2` in
the handler's `config`. The callback runs in the worker and receives the
formatted protobuf entries and the final error. This example avoids printing
the log lines, response body or credentials.

```elixir
defmodule DeliveryFailures do
  def handle(entries, {:error, status, _reason}) do
    IO.puts(:stderr, "Loki delivery failed for #{length(entries)} entries (#{status})")
  end
end
```

Queue overflow and formatting failures use drop Telemetry. They do not invoke
`on_failure`. Keep callbacks short and avoid calling `Glasgow.flush/0` inside
them because the worker would wait on itself.

The optional circuit breaker counts terminal failures separately per handler,
endpoint and tenant. While open it immediately fails new batches with
`{:error, 503, {:circuit, :open}}` and invokes the failure callback. It does
not hold those batches for replay. After the cooldown, one worker probes
the endpoint. Success resets the count and a failed probe restarts the cooldown.

HTTP errors retain their response body. Transport errors return
`{:error, 500, {:transport, reason}}` and other client errors carry
`{:client, error}`. Match on the reason to distinguish a connection failure
from a server response.

### Flush and shutdown

Use `Glasgow.flush(:glasgow, 30_000)` before a short-lived script exits.
A flush waits for previously accepted work, including retries. It returns `:ok`
even when delivery failed or the handler has no buffer. A call timeout exits
the caller and does not cancel the queued work.

Removing the handler or stopping the application normally gives each buffer
up to `shutdown_timeout` milliseconds to drain (15 seconds by default).
When time runs out the buffer cancels workers and reports outstanding entries.
A server may already have accepted an interrupted request. A crash or forced shutdown can lose pending events.
Use a durable store for records that must survive a process restart.

## Runtime statistics

Call `Glasgow.stats()` or `Glasgow.stats(:audit)` to inspect a running buffer.
Before its first event the result can be `nil`. The snapshot reports `queued`,
`capacity`, `queued_bytes` (nil with byte tracking disabled), `in_flight` workers,
`delivered`, `failed`, `dropped`, `retries` and `last_success` in UTC. Counts
reset on restart. A failed push and a queue drop have separate counters.

## Telemetry

Attach a listener once at startup. The following example prints a summary of
failed pushes and drops without sending new events through Logger.

```elixir
defmodule DeliveryMetrics do
  def record([:glasgow, :push], _, %{status: 204}, _), do: :ok

  def record([:glasgow, :push], %{count: n, duration: d}, meta, _) do
    ms = System.convert_time_unit(d, :native, :millisecond)
    IO.puts(:stderr, "#{meta.handler} failed #{n} entries in #{ms} ms (#{meta.status})")
  end

  def record([:glasgow, :drop], %{count: n}, meta, _) do
    IO.puts(:stderr, "#{meta.handler} dropped #{n} entries (#{meta.reason})")
  end
end

:ok = :telemetry.attach_many(
  "glasgow-delivery",
  [[:glasgow, :push], [:glasgow, :drop]],
  &DeliveryMetrics.record/4,
  nil
)
```

| Event | Measurements | Metadata |
| --- | --- | --- |
| `[:glasgow, :push]` | `count` and `duration` in native time units | `status` and `kind` (`:http`, `:transport`, `:client` or `:circuit`). Success is HTTP 204. |
| `[:glasgow, :drop]` | `count` | `reason` identifies the loss. |
| `[:glasgow, :queue]` | `queued`, `capacity`, `queued_bytes` | Snapshot on admission. |
| `[:glasgow, :batch]` | `bytes`, `compressed_bytes`, `streams` | Emitted after compression. |
| `[:glasgow, :retry]` | `attempt`, `delay` in milliseconds | Emitted before each HTTP retry. |
| `[:glasgow, :flush]` | `duration` in native time units | Emitted when an explicit flush of an active buffer completes. |

All events include `handler` in the metadata. Drop reasons include `:drop_oldest`,
`:drop_newest`, `:buffer_bytes`, `:line_bytes`, `:batch_bytes`, `:tenant`, `:label`,
`:format`, `:worker_exit`, `:shutdown_timeout` and `:unavailable`.
Admission listeners run on the logging process. Keep them fast.

Count entries by summing `count`. Each push event represents one completed
batch across all attempts. Direct sends return their outcome to the caller.

## Troubleshooting

| Symptom | First checks |
| --- | --- |
| Local output only | Check `:logger.get_handler_ids()`, the primary level, filters and Glasgow's `level`. Flush, inspect Telemetry and query the correct tenant and time range. |
| HTTP 400 | Check stream labels, event timestamps and whether Loki accepts structured metadata. Inspect the returned reason privately. |
| HTTP 401 or 403 | Verify the Loki user ID, token scope and tenant selection. Check for expired credentials. |
| HTTP 404 or redirect | Point `url` at the final base URL. Glasgow appends the push path and disables redirects. |
| HTTP 429 or frequent drops | Check ingestion limits and worker latency before increasing concurrency. Increasing queue capacity buys time during bursts and uses more memory. |
| `:format` drops | Check that the formatter handles OTP reports and format strings and returns valid chardata. |
| Snappyrex fails to compile | Check platform support and access to [GitHub release assets](https://github.com/c2bw/snappyrex/releases) from the build machine. For unsupported targets, follow the [source build instructions](https://github.com/c2bw/snappyrex/tree/v0.2.0#building-from-source). |

## Patch upgrade

For applications moving from 0.2.1, supply at least one label, remove unknown
options and check pattern matches on transport failures. For example, match
`{:error, 500, {:transport, :timeout}}` in place of `{:error, 500, :timeout}`.
The public send and flush arities are unchanged. Byte limits, dynamic labels,
JSON, tenant routing and circuit breaking require explicit configuration.
Static labels, Snappyrex compression and the default retry count are unchanged.

## Upgrade checklist

For applications moving from 0.1.x, follow these steps.

1. Set the dependency to `{:glasgow, "~> 0.2.5"}` and run `mix deps.update glasgow`.
2. Check the URL and label names against the [configuration reference](configuration.md).
   Remove duplicate labels and move credentials to `auth`.
3. Allow for batching. Set `batch_size: 1` if a worker should start as soon as
   each event arrives. Set `max_retries: 0` to disable automatic POST retries.
4. Check log volume and parsing rules. Reports and format strings now reach
   Loki, and the configured formatter controls the line text.
5. Update tests and scripts to flush before reading back a log. Existing
   `Glasgow.send/3` and `Glasgow.send/4` calls remain synchronous.

## Disk buffering and recovery

Set `spool_dir` to a private absolute path on a persistent volume. Allocate a
separate directory for each application instance. In this mode the logging
caller formats the event and synchronously writes a single-entry Protobuf
file before queue admission. This trades caller latency for recovery after a
worker or application crash. With disk buffering disabled the normal worker
performs formatting.

```elixir
%{
  url: System.fetch_env!("LOKI_URL"),
  labels: [{"app", "checkout"}],
  spool_dir: "/var/lib/checkout/glasgow",
  dead_letter: true
}
```

After registering the handler, run recovery explicitly during startup or a
quiet maintenance window.

```elixir
Glasgow.replay(:glasgow, :pending)
```

- A successful push removes the file. An interrupted or evicted entry can
  remain pending even when memory queue metrics report a drop.
- With `dead_letter: true`, a terminal failure or an entry too large for one
  request moves to the dead-letter set. After addressing the cause, use
  `Glasgow.replay(:glasgow, :dead)`. With the default `false` failures stay pending.
- Replay snapshots files, flushes active work, then sends one record at a time.
  It returns counts of delivered, failed and invalid records. Leave corrupt
  files for inspection. Retry `{:error, :busy}` after concurrent writers finish.
  Call replay from outside logging and delivery callbacks.
- Only files matching the handler ID, base URL and current tenant destinations
  are eligible. Restore the original routing settings to recover older files.
  Replay uses current credentials and the already formatted content. New
  redaction, sampling or formatting rules do not rewrite old files.

**Storage boundaries.** The directory contains plaintext log data. Protect it
with filesystem permissions and volume encryption. Use a disk quota, monitor
free space and set a retention policy for pending, dead and abandoned temporary
files. Memory queue limits do not bound disk usage. The library stores no
handler configuration or HTTP credentials in the records. Secrets included in
the log itself can still appear. Never share a directory between running nodes.

A storage write failure drops the event with reason `:spool_write`. Finalization
errors emit `[:glasgow, :storage]` with `reason: :finalize`. Interrupted writes
can leave temporary files. Power loss, filesystem errors and lost acknowledgements
can cause loss or duplicates. Replay is explicit and can repeat a successful
request whose file was not removed.

## Health, compression and metrics

`Glasgow.health(:glasgow)` reports local state without contacting Loki.
`:idle` means no buffer exists. `:degraded` indicates at least 90% queue use,
a recent failed delivery without a subsequent success, or an open or probing
circuit. Otherwise the status is `:healthy`. Check `last_success` as well when
your application expects ongoing traffic.

`Glasgow.stats/1` adds `sampled` (intentionally skipped entries), `bytes`,
`compressed_bytes` and `compression_ratio` (compressed divided by original
Protobuf bytes, nil before the first batch). These byte counts cover encoded
batches, excluding transport retries and HTTP headers. Sampling emits
`[:glasgow, :sample]` with `count` and metadata `handler` and `level`.

Expose `Glasgow.prometheus(:glasgow)` as the body of an existing Prometheus
scrape endpoint with content type `text/plain; version=0.0.4`. The function
returns text for one handler. It starts no HTTP server. Counters reset on buffer
restart. The handler ID is the only metric label.
