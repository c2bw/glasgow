# Testing and benchmarks

[GitHub Actions](https://github.com/c2bw/glasgow/actions/workflows/ci.yml)
checks pull requests and pushes to `main`, `develop`, `release/**` and `hotfix/**`.
The matrix pairs Elixir 1.20.0 and OTP 28 with Loki 3.4.3, and Elixir 1.20.2 and OTP 29 with Loki 3.5.0.
Both jobs use the precompiled Snappyrex library and run the offline suite with a
90% line coverage threshold and integration tests against disposable Loki.
The OTP 29 job also runs Credo and Dialyzer and uploads the HTML coverage report.
No external Loki credentials are needed.

Run the offline checks from a checkout of the Glasgow repository.

```sh
mix deps.get --check-locked
mix deps.unlock --check-unused
mix hex.audit
mix format --check-formatted
MIX_ENV=prod mix compile --warnings-as-errors
mix docs --warnings-as-errors
mix credo
mix test --cover --warnings-as-errors
mix dialyzer
```

The default suite uses mocks, StreamData properties and a loopback HTTP server.
It tests suspended dispatch, concurrent producers, overflow and blocked worker
shutdown. To repeat the stress tests, run
`mix test test/glasgow/hardening_test.exs --repeat-until-failure 15`.

The first live Loki test
registers a real OTP handler, sends plain, report and format-string events,
queries by structured metadata and checks isolation between tenants when
`LOKI_ORG_ID` is set. The second verifies JSON streams across multiple tenants.
The built-in formatter and the documented `Glasgow.send`, `Glasgow.flush` and
`Glasgow.stats` functions are public interfaces. The same applies to `Glasgow.configure`, `Glasgow.replay`, `Glasgow.health` and `Glasgow.prometheus`. Buffer internals and generated
Protobuf modules can change between releases.

## Run with disposable Loki

The integration test and benchmark write synthetic events. Use a dedicated
local instance. Stop the README demo first if it occupies port 13101.

```sh
docker run --rm -d --name glasgow-loki -p 127.0.0.1:13101:3100 grafana/loki:3.5.0 \
  -config.file=/etc/loki/local-config.yaml -auth.enabled=true
export LOKI_URL=http://127.0.0.1:13101 LOKI_ORG_ID=glasgow
until curl -fsS "$LOKI_URL/ready"; do sleep 2; done
mix test --include loki
MIX_ENV=test mix run bench/delivery.exs
docker stop glasgow-loki
```

For an existing single-tenant instance, unset `LOKI_ORG_ID` to skip the tenant
isolation assertion. Set `COUNT` to change the benchmark's event count.

## Interpret the benchmark

One local run with Loki 3.5.0, one worker and 1,000 short messages per case
produced these measurements.

| Batch size | Successful batches | Time through flush |
| --- | --- | --- |
| 1 | 1,000 | 1,425 ms |
| 100 | 10 | 34 ms |

The script calls the handler directly, then waits for `Glasgow.flush/2`.
It checks that successful push events account for all input entries.
It counts completed batches, so retries do not increase that counter.
It does not query Loki or measure search latency. The single-entry case runs
first and can include connection setup. Repeat with representative messages,
network latency and concurrency before tuning production settings.

## Regression checks

```sh
MIX_ENV=test SOAK_SECONDS=300 mix run bench/regression.exs
```

The regression job compares median BEAM reductions for packing 1,000 entries
into 8 KiB requests against encoding one large request on the same VM. A cost
above four times the reference fails CI. It then uses concurrent producers
and an in-process transport, draining each cycle. It checks all entries are
accounted for and caps retained buffer heap and ETS growth at 4 MiB after
garbage collection. This isolates queue behavior from network latency and
does not measure total VM memory. CI runs a short check on changes and a
five-minute check on the weekly schedule.
