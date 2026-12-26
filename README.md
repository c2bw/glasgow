# Glasgow

[![CI](https://github.com/c2bw/glasgow/actions/workflows/ci.yml/badge.svg?branch=develop)](https://github.com/c2bw/glasgow/actions/workflows/ci.yml)
[![Hex](https://img.shields.io/hexpm/v/glasgow.svg)](https://hex.pm/packages/glasgow)
[![HexDocs](https://img.shields.io/badge/docs-HexDocs-blue.svg)](https://hexdocs.pm/glasgow/)
[![Elixir](https://img.shields.io/badge/Elixir-~%3E%201.20-663399.svg)](https://elixir-lang.org/)
[![MIT license](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)

Glasgow sends Elixir Logger events to [Grafana Loki](https://grafana.com/oss/loki/).
Attach it as an OTP handler to forward ordinary messages, structured reports and
format strings from existing code. For a single synchronous push, use `Glasgow.send/3`.

* Batch events in a bounded queue and send Snappy-compressed Protobuf requests.
* Inspect delivery with `Glasgow.stats/0` and Telemetry.
* Optionally bound payload sizes, enable a circuit breaker or emit JSON.
* Group events into streams by level or metadata and route tenants through an explicit map.
* Select structured metadata per entry and authenticate to hosted or multi-tenant Loki.
* Optionally sample by level, mask sensitive keys and capture trace metadata.
* [Recover persisted entries](guides/operations.md#disk-buffering-and-recovery) and inspect health with `Glasgow.health/0`.

## Installation

Add the following entry to the dependency list in `mix.exs` and run `mix deps.get`.

```elixir
{:glasgow, "~> 0.2.5"}
```

Glasgow requires Elixir `~> 1.20`. Starting with Snappyrex 0.2.0, builds on
[supported platforms](https://github.com/c2bw/snappyrex/tree/v0.2.0#installation)
download a precompiled library and verify its checksum. Rust is only required
for [source builds](https://github.com/c2bw/snappyrex/tree/v0.2.0#building-from-source).

## Quick start

Start a disposable local Loki instance. The example uses a tenant called `demo`.

```sh
docker run --rm -d --name glasgow-demo -p 127.0.0.1:13101:3100 grafana/loki:3.5.0 \
  -config.file=/etc/loki/local-config.yaml -auth.enabled=true
until curl -fsS http://127.0.0.1:13101/ready; do sleep 2; done
```

Run `iex -S mix` in your application and paste this example once.

```elixir
require Logger

:ok = :logger.add_handler(:glasgow, Glasgow, %{
  formatter: Logger.Formatter.new(format: "$level $message"),
  config: %{
    url: "http://127.0.0.1:13101",
    org_id: "demo",
    labels: [{"service_name", "checkout"}],
    structured_metadata: [:request_id]
  }
})

Logger.info("order accepted", request_id: "req-42")
:ok = Glasgow.flush()
```

Check what Loki stored from a second terminal. Look for `info order accepted`
in the response. The query filters on the request ID without creating a stream per request.

```sh
curl -fsSG http://127.0.0.1:13101/loki/api/v1/query_range \
  -H 'X-Scope-OrgID: demo' \
  --data-urlencode 'query={service_name="checkout"} | request_id="req-42"'
```

For a synchronous delivery result, try this in the same IEx session.

```elixir
Glasgow.send("http://127.0.0.1:13101", [{"service_name", "checkout"}],
  "inventory refreshed", nil, org_id: "demo")
```

Exit IEx and run `docker stop glasgow-demo` when finished.

## How delivery works

```mermaid
flowchart LR
  A[Logger] --> B[Level and filters]
  B --> C[Bounded queue]
  C --> D[Batch workers]
  D --> E[Format and compress]
  E --> F[Loki]
  F -->|Transient failure| G[Retry with backoff]
  G --> F
```

By default, each handler queues up to 10,000 events and sends batches of up to
100 with one worker. A one-second timer triggers partial batches. After buffer startup,
logging processes reserve queue space directly in ETS without waiting for a worker
reply. Workers handle network I/O and, by default, formatting. Optional disk buffering moves formatting and file writes to the caller.

**Delivery is best effort.** A full queue discards the oldest waiting entry by
default. Crashes can lose queued events and retries can produce duplicates.
`Glasgow.flush/0` waits for processing to finish. Check Telemetry for the outcome.

## Guides

* [Configuration](guides/configuration.md) covers application startup, every option, Grafana Cloud and formatters.
* [Operations](guides/operations.md) covers failure handling, Telemetry, troubleshooting and upgrades from 0.1.x.
* [Testing and benchmarks](guides/testing.md) explains how to reproduce the local measurements.
* [Changelog](CHANGELOG.md) tracks releases and package versions.

## License

[MIT](LICENSE)
