defmodule Glasgow.Loki.Batch do
  @moduledoc false

  alias Protobuf.Wire.Varint

  # Encode each entry once. Only the enclosing length prefixes change as a
  # stream grows. Fields correspond to StreamAdapter and PushRequest in push.proto.
  def split(rows, limit) do
    rows
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.flat_map(fn {labels, group} -> stream_parts(labels, group, limit) end)
    |> pack(limit)
  end

  defp stream_parts(labels, group, limit) do
    stream = if is_list(labels), do: Glasgow.Loki.Request.stream([], labels), else: %Logproto.StreamAdapter{labels: labels}
    prefix = Logproto.StreamAdapter.encode(stream)
    sorted = Enum.sort_by(group, fn {_, e, _} -> {e.timestamp.seconds, e.timestamp.nanos} end)
    empty = {byte_size(prefix), []}

    {parts, last} =
      Enum.map_reduce(sorted, empty, fn {_, entry, path}, {size, items} = part ->
        data = Logproto.EntryAdapter.encode(entry)
        frame = [18, Varint.encode(byte_size(data)), data]
        item = {frame, entry, path}
        n = IO.iodata_length(frame)

        cond do
          framed_size(size + n) <= limit -> {nil, {size + n, [item | items]}}
          framed_size(byte_size(prefix) + n) > limit -> {{:oversize, path}, part}
          true -> {finish(prefix, part), {byte_size(prefix) + n, [item]}}
        end
      end)

    Enum.reject(parts ++ [finish(prefix, last)], &is_nil/1)
  end

  defp framed_size(n), do: 1 + IO.iodata_length(Varint.encode(n)) + n
  defp finish(_, {_, []}), do: nil

  defp finish(prefix, {size, items}) do
    rows = Enum.reverse(items)
    data = [10, Varint.encode(size), prefix, Enum.map(rows, &elem(&1, 0))]
    {framed_size(size), data, rows}
  end

  defp pack(parts, limit) do
    {skipped, streams} = Enum.split_with(parts, &match?({:oversize, _}, &1))

    batches =
      Enum.chunk_while(
        streams,
        {0, []},
        fn {n, _, _} = part, {size, acc} ->
          if size + n > limit, do: {:cont, build(acc), {n, [part]}}, else: {:cont, {size + n, [part | acc]}}
        end,
        fn
          {_, []} -> {:cont, nil}
          {_, acc} -> {:cont, build(acc), nil}
        end
      )

    {skipped, batches}
  end

  defp build(parts) do
    ordered = Enum.reverse(parts)
    raw = ordered |> Enum.map(&elem(&1, 1)) |> IO.iodata_to_binary()
    rows = Enum.flat_map(ordered, &elem(&1, 2))
    %{raw: raw, streams: length(parts), entries: Enum.map(rows, &elem(&1, 1)), paths: Enum.map(rows, &elem(&1, 2))}
  end
end
