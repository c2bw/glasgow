defmodule Glasgow.Policy do
  @moduledoc false

  def apply_event(c, event) do
    if keep?(Map.get(c.sampling, event.level, 1)) do
      event = trace(event, c.trace_context)
      event = if c.redactor, do: c.redactor.(event), else: event
      %{level: _, msg: _, meta: meta} = event
      true = is_map(meta)
      {:ok, redact(event, c.redact)}
    else
      {:error, :sampled}
    end
  catch
    _, _ -> {:error, :policy}
  end

  defp keep?(p) when p == 1, do: true
  defp keep?(p), do: :rand.uniform() <= p

  defp trace(event, nil), do: event

  defp trace(event, fun) do
    ids = Map.take(fun.(event), [:trace_id, :span_id])
    %{event | meta: Map.merge(event.meta, ids)}
  end

  defp redact(event, []), do: event

  defp redact(event, fields) do
    keys = MapSet.new(fields, &(to_string(&1) |> String.downcase()))
    %{event | meta: clean(event.meta, keys), msg: clean(event.msg, keys)}
  end

  defp clean(map, keys) when is_map(map) do
    :maps.map(fn k, v -> field(k, v, keys) end, map)
  end

  defp clean({k, v}, keys) when is_atom(k) or is_binary(k), do: {k, field(k, v, keys)}
  defp clean(tuple, keys) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> clean(keys) |> List.to_tuple()
  defp clean([head | tail], keys), do: [clean(head, keys) | clean(tail, keys)]
  defp clean(other, _), do: other

  defp field(k, v, keys) when is_atom(k) or is_binary(k) do
    if MapSet.member?(keys, String.downcase(to_string(k))), do: "[REDACTED]", else: clean(v, keys)
  end

  defp field(_, v, keys), do: clean(v, keys)
end
