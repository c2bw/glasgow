defmodule Glasgow.Log do
  @moduledoc false
  alias Glasgow.{Circuit, Queue}
  alias Glasgow.Loki.{Client, Request}

  def deliver(q, config, batch) do
    started = System.monotonic_time()

    batch
    |> Enum.flat_map(fn {formatter, event} -> prepare(q, config, formatter, event) end)
    |> deliver_rows(q, config, started)
  end

  defp prepare(q, c, {formatter, options}, event) do
    options = if formatter == Logger.Formatter, do: %{options | metadata: c.metadata}, else: options
    line = formatter.format(event, options) |> IO.chardata_to_string()

    # Truncating serialized JSON would produce invalid log lines.
    policy = if formatter == Glasgow.JSONFormatter, do: %{c | oversized_line: :drop}, else: c

    with {:ok, line} <- limit(line, policy),
         {:ok, labels} <- labels(c.labels, event) do
      entry = Request.entry(line, Glasgow.Timestamp.from(event.meta.time))

      pairs =
        for {key, value} <- Map.take(event.meta, c.structured_metadata) do
          %Logproto.LabelPairAdapter{name: Atom.to_string(key), value: text(value)}
        end

      [{labels, %{entry | structuredMetadata: pairs}}]
    else
      {:error, reason} ->
        Queue.drop(q, reason)
        []
    end
  catch
    _, _ ->
      Queue.drop(q, :format)
      []
  end

  defp text(v), do: if(is_binary(v) and String.valid?(v), do: v, else: inspect(v))

  defp labels(spec, event) do
    resolved =
      Enum.map(spec, fn
        {key, {:event, :level}} ->
          {key, Atom.to_string(event.level)}

        {key, {:metadata, field}} ->
          {key, Map.get(event.meta, field)}

        {key, {:metadata, field, allowed}} ->
          value = Map.get(event.meta, field)
          {key, if(value in allowed, do: value)}

        pair ->
          pair
      end)

    if Enum.all?(resolved, fn {_, v} -> is_binary(v) and String.valid?(v) end), do: {:ok, resolved}, else: {:error, :label}
  end

  defp limit(line, %{max_line_bytes: max}) when byte_size(line) <= max, do: {:ok, line}
  defp limit(_, %{oversized_line: :drop}), do: {:error, :line_bytes}

  defp limit(line, c) do
    case :unicode.characters_to_binary(binary_part(line, 0, c.max_line_bytes)) do
      {:incomplete, valid, _} -> {:ok, valid}
      valid when is_binary(valid) -> {:ok, valid}
    end
  end

  defp deliver_rows([], _, _, _), do: :ok

  defp deliver_rows(rows, q, c, started) do
    request =
      rows
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {labels, entries} -> Request.stream(entries, labels) end)
      |> Request.push_request()

    cond do
      c.max_batch_bytes == :infinity or byte_size(Logproto.PushRequest.encode(request)) <= c.max_batch_bytes ->
        push(q, c, request, started)

      length(rows) == 1 ->
        Queue.drop(q, :batch_bytes)

      true ->
        {left, right} = Enum.split(rows, div(length(rows), 2))
        deliver_rows(left, q, c, started)
        deliver_rows(right, q, c, System.monotonic_time())
    end
  end

  defp push(q, c, request, started) do
    entries = Enum.flat_map(request.streams, & &1.entries)
    result = Circuit.run(q, c, fn -> send_request(request, q, c) end)
    {status, kind} = outcome(result)
    count = length(entries)
    Queue.inc(q, if(result == :ok, do: :delivered, else: :failed), count)
    if result == :ok, do: :ets.insert(q.counters, {:last_success, DateTime.utc_now()})
    Queue.emit(q, :push, %{count: count, duration: System.monotonic_time() - started}, %{status: status, kind: kind})
    if result != :ok, do: failure(c.on_failure, entries, result)
  end

  defp send_request(request, q, c) do
    Client.push(request, c.url, [queue: q] ++ Glasgow.Configuration.client_options(c))
  catch
    _, reason -> {:error, 500, {:client, reason}}
  end

  defp outcome(:ok), do: {204, :http}
  defp outcome({:error, status, {kind, _}}) when kind in [:transport, :client, :circuit], do: {status, kind}
  defp outcome({:error, status, _}), do: {status, :http}

  defp failure(nil, entries, {:error, status, _}) do
    IO.puts(:stderr, "Glasgow: failed to deliver #{length(entries)} entries (status #{status})")
  end

  defp failure(callback, entries, error) do
    callback.(entries, error)
  catch
    _, _ -> IO.puts(:stderr, "Glasgow: on_failure callback failed")
  end
end
