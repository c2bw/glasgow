defmodule Glasgow.Circuit do
  @moduledoc false

  # Failures are isolated by endpoint and tenant. Only one worker probes after cooldown.
  def run(_q, %{circuit_breaker: nil}, fun), do: fun.()

  def run(q, c, fun) do
    key = {:circuit, c.url, c.org_id}
    table = q.counters

    if permit?(table, key) do
      result = fun.()

      case result do
        :ok -> :ets.delete(table, key)
        {:error, _, _} -> failed(table, key, c.circuit_breaker)
      end

      result
    else
      {:error, 503, {:circuit, :open}}
    end
  end

  defp permit?(table, key) do
    case :ets.lookup(table, key) do
      [] ->
        true

      [{_, _, nil}] ->
        true

      [{_, _, owner} = row] when is_pid(owner) ->
        not Process.alive?(owner) and claim_probe(table, row)

      [{_, _, until} = row] ->
        System.monotonic_time(:millisecond) >= until and claim_probe(table, row)
    end
  end

  # A killed worker cannot release its probe. Its successor can claim the stale row.
  defp claim_probe(table, {key, n, _} = row) do
    :ets.select_replace(table, [{row, [], [{:const, {key, n, self()}}]}]) == 1
  end

  defp failed(table, key, opts) do
    failures = :ets.update_counter(table, key, {2, 1}, {key, 0, nil})

    if failures >= opts.threshold do
      :ets.insert(table, {key, failures, System.monotonic_time(:millisecond) + opts.cooldown})
    end
  end
end
