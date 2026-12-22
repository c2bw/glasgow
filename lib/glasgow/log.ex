defmodule Glasgow.Log do
  @moduledoc false
  alias Glasgow.{Circuit, Queue}
  alias Glasgow.Loki.{Batch, Client, Request}
  alias Glasgow.Spool

  def deliver(q, config, batch) do
    started = System.monotonic_time()

    {skipped, batches} =
      batch
      |> Enum.flat_map(&prepare(q, config, &1))
      |> Batch.split(config.max_batch_bytes)

    for {:oversize, path} <- skipped do
      Queue.drop(q, :batch_bytes)
      Spool.finish(q, config, path, :oversize)
    end

    batches
    |> Enum.with_index()
    |> Enum.map(fn {part, i} ->
      push(q, config, part, if(i == 0, do: started, else: System.monotonic_time()))
    end)
  end

  def prepare(_q, _config, {:prepared, row}), do: [row]

  def prepare(q, c, {{formatter, options}, event}) do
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

      [{labels, %{entry | structuredMetadata: pairs}, nil}]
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

  defp push(q, c, request, started) do
    entries = request.entries
    result = Circuit.run(q, c, fn -> send_request(request, q, c) end)
    {status, kind} = outcome(result)
    count = length(entries)
    Queue.inc(q, if(result == :ok, do: :delivered, else: :failed), count)

    if result == :ok do
      :ets.insert(q.counters, [{:last_success, DateTime.utc_now()}, {:consecutive_failures, 0}])
    else
      Queue.inc(q, :consecutive_failures, 1)
    end

    Queue.emit(q, :push, %{count: count, duration: System.monotonic_time() - started}, %{status: status, kind: kind})
    if c.spool_dir, do: Enum.each(request.paths, &Spool.finish(q, c, &1, result))
    if result != :ok, do: failure(c.on_failure, entries, result)
    result
  end

  defp send_request(request, q, c) do
    Client.push_encoded(request.raw, request.streams, c.url, [queue: q] ++ Glasgow.Configuration.client_options(c))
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
