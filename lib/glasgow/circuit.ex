defmodule Glasgow.Circuit do
  @moduledoc false

  def status(q) do
    states = :ets.match(q.counters, {{:circuit, :_, :_}, :_, :_, :"$1"}) |> List.flatten()

    cond do
      Enum.any?(states, &is_integer/1) -> :open
      Enum.any?(states, &is_pid/1) -> :half_open
      true -> :closed
    end
  end

  def run(_q, %{circuit_breaker: nil}, fun), do: fun.()

  def run(q, config, fun) do
    key = {:circuit, config.url, config.org_id}
    table = q.counters
    :ets.insert_new(table, {key, 0, 0, :closed})

    case admit(table, key) do
      :open ->
        {:error, 503, {:circuit, :open}}

      {:ok, generation} ->
        result = fun.()
        finish(table, key, generation, result, config.circuit_breaker)
        result
    end
  end

  defp admit(table, key) do
    [{_, generation, failures, state} = row] = :ets.lookup(table, key)

    cond do
      state == :closed -> {:ok, generation}
      blocked?(state) -> :open
      replace(table, row, {key, generation + 1, failures, self()}) -> {:ok, generation + 1}
      true -> admit(table, key)
    end
  end

  defp blocked?(owner) when is_pid(owner), do: Process.alive?(owner)
  defp blocked?(until), do: System.monotonic_time(:millisecond) < until

  # Requests may finish out of order. An open circuit and each recovery probe
  # invalidate all earlier permissions, including those held by slow successes.
  defp finish(table, key, generation, result, opts) do
    case :ets.lookup(table, key) do
      [{_, ^generation, failures, state} = row] ->
        next =
          cond do
            result == :ok -> {key, generation, 0, :closed}
            state == :closed and failures + 1 < opts.threshold -> {key, generation, failures + 1, :closed}
            true -> {key, generation + 1, failures + 1, System.monotonic_time(:millisecond) + opts.cooldown}
          end

        unless replace(table, row, next), do: finish(table, key, generation, result, opts)

      _ ->
        :ok
    end
  end

  defp replace(table, row, next), do: :ets.select_replace(table, [{row, [], [{:const, next}]}]) == 1
end
