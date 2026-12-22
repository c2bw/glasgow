defmodule Glasgow.Spool do
  @moduledoc false
  alias Glasgow.{Log, Queue}

  def enqueue(q, %{spool_dir: nil} = c, formatter, event), do: Queue.put(q, c, formatter, event)

  def enqueue(q, c, formatter, event) do
    key = {:writing, make_ref()}
    :ets.insert(q.counters, {key, self()})

    try do
      persist(q, c, formatter, event)
    after
      :ets.delete(q.counters, key)
    end
  end

  defp persist(q, c, formatter, event) do
    case Log.prepare(q, c, {formatter, event}) do
      [] ->
        :ok

      [{labels, entry, nil}] ->
        case save(q, c, labels, entry) do
          {:ok, path} -> Queue.put(q, c, :prepared, {labels, entry, path})
          {:error, _} -> Queue.drop(q, :spool_write)
        end
    end
  end

  # Scope records by destination without writing runtime credentials or
  # executable formatter options. Records contain one formatted protobuf entry.
  defp directory(id, c) do
    scope = :erlang.term_to_binary({id, c.url, c.org_id})
    Path.join(c.spool_dir, Base.encode16(:crypto.hash(:sha256, scope)))
  end

  defp save(q, c, labels, entry) do
    dir = directory(q.id, c)
    name = "#{System.system_time(:nanosecond)}-#{Base.encode16(:crypto.strong_rand_bytes(12))}.pending"
    path = Path.join(dir, name)
    tmp = path <> ".tmp"
    bytes = Logproto.StreamAdapter.encode(Glasgow.Loki.Request.stream([entry], labels))

    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700),
         :ok <- File.write(tmp, bytes, [:binary, :exclusive, :sync]),
         :ok <- File.rename(tmp, path) do
      {:ok, path}
    else
      error ->
        File.rm(tmp)
        error
    end
  end

  def finish(_, _, nil, _), do: :ok

  def finish(q, c, path, result) do
    outcome =
      cond do
        result == :ok -> File.rm(path)
        c.dead_letter -> File.rename(path, Path.rootname(path) <> ".dead")
        true -> :ok
      end

    if outcome != :ok, do: Queue.emit(q, :storage, %{count: 1}, %{reason: :finalize})
  end

  def replay(q, c, source) do
    tenants =
      case c.tenant_route do
        nil -> [c.org_id]
        {_, routes} -> routes |> Map.values() |> Enum.uniq()
      end

    key = {{__MODULE__, q.id}, self()}

    case :global.trans(key, fn -> recover(q, c, source, tenants) end, [node()], 0) do
      :aborted -> {:error, :busy}
      result -> result
    end
  rescue
    error in File.Error -> {:error, error.reason}
  end

  defp recover(q, c, source, tenants) do
    # Snapshot names before flushing. New writes cannot enter this replay,
    # and a producer still between rename and admission requires a retry.
    snapshot = for org <- tenants, config = %{c | org_id: org}, path <- files(directory(q.id, config), source), do: {config, path}

    if Enum.any?(:ets.match_object(q.counters, {{:writing, :_}, :_}), fn {_, pid} -> Process.alive?(pid) end) do
      {:error, :busy}
    else
      Glasgow.flush(q.id, :infinity)

      replay_snapshot(snapshot, q)
    end
  end

  defp replay_snapshot(snapshot, q) do
    Enum.reduce(snapshot, %{delivered: 0, failed: 0, invalid: 0}, fn {config, path}, acc ->
      if File.exists?(path), do: Map.update!(acc, replay_file(q, config, path), &(&1 + 1)), else: acc
    end)
  end

  defp files(dir, source) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, "." <> Atom.to_string(source)))
        |> Enum.sort()
        |> Enum.map(&Path.join(dir, &1))

      {:error, :enoent} ->
        []

      {:error, reason} ->
        raise File.Error, reason: reason, action: "list", path: dir
    end
  end

  defp replay_file(q, c, path) do
    with {:ok, %{type: :regular}} <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         %{labels: labels, entries: [%{timestamp: %Google.Protobuf.Timestamp{}} = entry]} when labels != "" <-
           Logproto.StreamAdapter.decode(bytes) do
      case Log.deliver(q, c, [{:prepared, {labels, entry, path}}]) do
        [:ok] -> :delivered
        _ -> :failed
      end
    else
      _ -> :invalid
    end
  rescue
    _ -> :invalid
  end
end
