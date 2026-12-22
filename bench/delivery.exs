url = System.fetch_env!("LOKI_URL")
count = String.to_integer(System.get_env("COUNT", "1000"))
org = System.get_env("LOKI_ORG_ID", "glasgow")
counters = :counters.new(2, [:atomics])

defmodule Benchmark do
  def record(_, %{count: n}, %{status: 204}, counters) do
    :counters.add(counters, 1, 1)
    :counters.add(counters, 2, n)
  end

  def record(_, _, _, _), do: :ok
end

:telemetry.attach("benchmark", [:glasgow, :push], &Benchmark.record/4, counters)

for size <- [1, 100] do
  config = %{url: url, org_id: org, labels: [{"app", "glasgow_bench"}], batch_size: size, max_buffer_size: count}
  {:ok, h} = Glasgow.adding_handler(%{id: :benchmark, config: config, formatter: Logger.Formatter.new(format: "$message")})
  :counters.put(counters, 1, 0)
  :counters.put(counters, 2, 0)

  {us, :ok} =
    :timer.tc(fn ->
      for i <- 1..count do
        Glasgow.log(%{level: :info, msg: {:string, "benchmark event #{i}"}, meta: %{time: System.system_time(:microsecond)}}, h)
      end

      Glasgow.flush(:benchmark, :infinity)
    end)

  ^count = :counters.get(counters, 2)
  IO.inspect(%{batch_size: size, requests: :counters.get(counters, 1), events: count, ms: us / 1000})
  Glasgow.removing_handler(h)
end
