defmodule Glasgow.Configuration.Delivery do
  @moduledoc false
  def validate_limits(c) do
    cond do
      c.shutdown_timeout not in 1..4_294_967_295 ->
        {:error, "invalid shutdown_timeout"}

      not Enum.all?([c.max_buffer_bytes, c.max_batch_bytes, c.max_line_bytes], &(&1 == :infinity or (is_integer(&1) and &1 > 0))) ->
        {:error, "byte limits must be positive integers or :infinity"}

      c.oversized_line not in [:truncate, :drop] ->
        {:error, "invalid oversized_line"}

      not valid_route?(c.tenant_route) ->
        {:error, "invalid tenant_route"}

      not valid_breaker?(c.circuit_breaker) ->
        {:error, "invalid circuit_breaker"}

      true ->
        :ok
    end
  end

  defp valid_route?(nil), do: true

  defp valid_route?({key, routes}) when is_atom(key) and is_map(routes) and map_size(routes) > 0 do
    Enum.all?(routes, fn {_, org} -> Glasgow.Configuration.HTTP.header_value?(org) end)
  end

  defp valid_route?(_), do: false

  defp valid_breaker?(nil), do: true

  defp valid_breaker?(%{threshold: n, cooldown: ms} = opts) do
    map_size(opts) == 2 and is_integer(n) and n > 0 and is_integer(ms) and ms > 0
  end

  defp valid_breaker?(_), do: false

  defp valid_retries?(n), do: is_integer(n) and n >= 0
  defp valid_callback?(f), do: is_nil(f) or is_function(f, 2)

  def validate_delivery(config) do
    positive = [:batch_size, :flush_interval, :max_buffer_size, :max_concurrency]

    cond do
      Enum.any?(positive, fn key ->
        value = Map.fetch!(config, key)
        not is_integer(value) or value <= 0
      end) ->
        {:error, "batch_size, flush_interval, max_buffer_size and max_concurrency must be positive integers"}

      config.flush_interval > 4_294_967_295 ->
        {:error, "flush_interval too large"}

      not valid_keys?(config.structured_metadata) ->
        {:error, "invalid structured_metadata"}

      config.overflow not in [:drop_oldest, :drop_newest] ->
        {:error, "invalid overflow policy"}

      not valid_retries?(config.max_retries) ->
        {:error, "invalid max_retries"}

      not valid_callback?(config.on_failure) ->
        {:error, "on_failure must have arity 2"}

      true ->
        :ok
    end
  end

  defp valid_keys?(keys) do
    is_list(keys) and Enum.all?(keys, &(is_atom(&1) and Glasgow.Configuration.Labels.valid_name?(Atom.to_string(&1))))
  end

  def validate_level(level) when is_atom(level), do: valid_level?(level)
  def validate_level(level), do: {:error, "invalid log level: #{inspect(level)}"}

  defp valid_level?(level) do
    Logger.levels()
    |> Enum.member?(level)
    |> case do
      true -> :ok
      false -> {:error, "invalid log level: #{inspect(level)}"}
    end
  end
end
