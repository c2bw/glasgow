# Testing and benchmarks

Run these commands from a checkout of the Glasgow repository.

```sh
mix deps.get
mix format --check-formatted
mix test
mix docs
```

The default suite uses mocks and a loopback HTTP server. The optional Loki test
registers a real OTP handler, sends plain, report and format-string events,
queries by structured metadata and checks isolation between tenants when
`LOKI_ORG_ID` is set.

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
