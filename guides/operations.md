# Operating Glasgow

## Delivery and backpressure

Each handler has its own queue. An accepted event keeps the configuration it
arrived with. A configuration change cannot send queued entries to a new tenant.
Workers format events, sort entries by timestamp within a batch, encode Protobuf,
compress with Snappy and POST to `/loki/api/v1/push`.

A busy worker can delay a partial batch beyond `flush_interval`. With more than
one worker, a later batch may arrive first. The queue limit counts events, so
large reports can use considerably more memory than short messages.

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

### Flush and shutdown

Use `Glasgow.flush(:glasgow, 30_000)` before a short-lived script exits.
A flush waits for previously accepted work, including retries. It returns `:ok`
even when delivery failed or the handler has no buffer. A call timeout exits
the caller and does not cancel the queued work.

Removing the handler or stopping the application normally gives each buffer
up to 15 seconds to drain. A crash or forced shutdown can lose pending events.
Use a durable store for records that must survive a process restart.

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
| `[:glasgow, :push]` | `count` formatted entries and `duration` in native time units, including formatting and retries | `handler` and final `status`. HTTP 204 means success. Transport failures also use 500. |
| `[:glasgow, :drop]` | `count` discarded entries | `handler` and `reason`, one of `:drop_oldest`, `:drop_newest`, `:format`, `:worker_exit` or `:unavailable`. |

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
| Native dependency fails to compile | Run `rustc --version` and `cargo --version` in the build environment. Install the Rust toolchain there and retry `mix deps.compile snappyrex`. |

## Upgrade checklist

For applications moving from 0.1.x, follow these steps.

1. Set the dependency to `{:glasgow, "~> 0.2.1"}` and run `mix deps.update glasgow`.
2. Check the URL and label names against the [configuration reference](configuration.md).
   Remove duplicate labels and move credentials to `auth`.
3. Allow for batching. Set `batch_size: 1` if a worker should start as soon as
   each event arrives. Set `max_retries: 0` to disable automatic POST retries.
4. Check log volume and parsing rules. Reports and format strings now reach
   Loki, and the configured formatter controls the line text.
5. Update tests and scripts to flush before reading back a log. Existing
   `Glasgow.send/3` and `Glasgow.send/4` calls remain synchronous.
