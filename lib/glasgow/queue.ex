defmodule Glasgow.Queue do
  @moduledoc false

  # Owned by the buffer. Producers reserve both limits in one ETS operation.
  # Only a single wake-up signal is outstanding, even if dispatch is suspended.
  def new(id) do
    events = :ets.new(:events, [:ordered_set, :public])
    counters = :ets.new(:counters, [:set, :public, write_concurrency: true])
    :ets.insert(counters, {:size, 0, 0, 0})
    %{id: id, events: events, counters: counters, owner: self()}
  end

  def put(q, config, formatter, event) do
    writer = {:writer, make_ref()}
    :ets.insert(q.counters, {writer, self()})

    try do
      admit(q, config, formatter, event)
    after
      :ets.delete(q.counters, writer)
    end
  end

  defp admit(q, config, formatter, event) do
    item = {config, formatter, event}
    bytes = if config.max_buffer_bytes == :infinity, do: 0, else: :erlang.external_size(item)
    :ets.insert(q.counters, {:limits, config.max_buffer_size, config.max_buffer_bytes, config.shutdown_timeout})

    cond do
      :ets.member(q.counters, :closing) ->
        drop(q, :unavailable)

      bytes > config.max_buffer_bytes ->
        drop(q, :buffer_bytes)

      reserve(q, config, bytes) ->
        key = marker()
        :ets.insert(q.events, {key, bytes, item})
        wake(q, key)

      true ->
        drop(q, :drop_newest)
    end
  end

  defp wake(q, key) do
    # Shutdown may have started between reservation and insertion.
    if :ets.member(q.counters, :closing) do
      if take(q, key), do: drop(q, :unavailable)
    else
      if :ets.insert_new(q.counters, {:wake}), do: send(q.owner, :dispatch)
      emit(q, :queue, depth(q))
    end
  end

  def marker, do: System.unique_integer([:positive, :monotonic])

  defp reserve(q, c, bytes) do
    guards = [{:<, :"$1", c.max_buffer_size}, {:"=<", {:+, :"$2", bytes}, c.max_buffer_bytes}]
    update = [{{:size, :"$1", :"$2", :"$3"}, guards, [{{:size, {:+, :"$1", 1}, {:+, :"$2", bytes}, {:+, :"$3", 1}}}]}]

    cond do
      :ets.select_replace(q.counters, update) == 1 -> true
      c.overflow == :drop_newest -> false
      true -> evict(q, c, bytes)
    end
  end

  defp evict(q, c, bytes) do
    case :ets.first(q.events) do
      :"$end_of_table" ->
        false

      key ->
        if take(q, key), do: drop(q, :drop_oldest)
        reserve(q, c, bytes)
    end
  end

  def take(q, key) do
    case :ets.take(q.events, key) do
      [{_, bytes, item}] ->
        :ets.update_counter(q.counters, :size, [{2, -1}, {3, -bytes}, {4, 1}])
        item

      [] ->
        nil
    end
  end

  def first(q), do: :ets.first_lookup(q.events)

  # A producer can be killed between reserving, inserting and notifying.
  # Only reconcile when writers are quiescent. The revision prevents an
  # intervening reservation or eviction from being overwritten by our scan.
  def recover(q) do
    for {key, pid} <- :ets.match_object(q.counters, {{:writing, :_}, :_}), not Process.alive?(pid) do
      :ets.delete(q.counters, key)
    end

    [snapshot] = :ets.lookup(q.counters, :size)
    writers = :ets.match_object(q.counters, {{:writer, :_}, :_})

    if writers != [] and Enum.all?(writers, fn {_, pid} -> not Process.alive?(pid) end) do
      {count, bytes} = :ets.foldl(fn {_, size, _}, {n, sum} -> {n + 1, sum + size} end, {0, 0}, q.events)
      next = {:size, count, bytes, elem(snapshot, 3) + 1}

      reconcile(q, writers, snapshot, next)
    end
  end

  defp reconcile(q, writers, snapshot, next) do
    if :ets.select_replace(q.counters, [{snapshot, [], [{:const, next}]}]) == 1 do
      for {key, _} <- writers, do: :ets.delete(q.counters, key)
      :ets.delete(q.counters, :wake)
    end
  end

  # Keep terminal outcomes with the worker until DOWN. This is one atomic
  # write per outcome, so a kill cannot separate progress from accounting.
  def inc(%{worker: pid} = q, key, n) when key in [:delivered, :failed, :dropped] do
    field = Map.fetch!(%{delivered: 2, failed: 3, dropped: 4}, key)
    :ets.update_counter(q.counters, {:progress, pid}, {field, n}, {{:progress, pid}, 0, 0, 0})
  end

  def inc(q, key, amount), do: :ets.update_counter(q.counters, key, amount, {key, 0})

  def finish_worker(q, pid, count, reason) do
    {ok, failed, dropped} =
      case :ets.take(q.counters, {:progress, pid}) do
        [{_, ok, failed, dropped}] -> {ok, failed, dropped}
        [] -> {0, 0, 0}
      end

    inc(q, :delivered, ok)
    inc(q, :failed, failed)
    inc(q, :dropped, dropped)
    drop(q, reason, count - ok - failed - dropped)
  end

  def drop(q, reason, count \\ 1)
  def drop(_, _, 0), do: :ok

  def drop(q, reason, count) do
    inc(q, :dropped, count)
    emit(q, :drop, %{count: count}, %{reason: reason})
  end

  def emit(q, name, measurements, meta \\ %{}) do
    previous = Process.put(:glasgow_internal, true)

    try do
      :telemetry.execute([:glasgow, name], measurements, Map.put(meta, :handler, q.id))
    after
      if previous, do: Process.put(:glasgow_internal, previous), else: Process.delete(:glasgow_internal)
    end
  end

  defp depth(q) do
    [{:size, count, bytes, _}] = :ets.lookup(q.counters, :size)

    {capacity, limit} =
      case :ets.lookup(q.counters, :limits) do
        [{_, cap, max_bytes, _}] -> {cap, max_bytes}
        [] -> {0, :infinity}
      end

    %{queued: count, capacity: capacity, queued_bytes: if(limit != :infinity, do: bytes)}
  end

  def stats(q) do
    values =
      for key <- [:in_flight, :delivered, :failed, :retries, :dropped, :sampled, :bytes, :compressed_bytes, :consecutive_failures],
          into: %{} do
        {key, :ets.lookup_element(q.counters, key, 2, 0)}
      end

    pending = :ets.match_object(q.counters, {{:progress, :_}, :_, :_, :_})

    totals =
      Enum.reduce(pending, values, fn {_, ok, failed, dropped}, acc ->
        %{acc | delivered: acc.delivered + ok, failed: acc.failed + failed, dropped: acc.dropped + dropped}
      end)

    ratio = if totals.bytes > 0, do: totals.compressed_bytes / totals.bytes

    Map.merge(depth(q), totals)
    |> Map.put(:last_success, :ets.lookup_element(q.counters, :last_success, 2, nil))
    |> Map.put(:compression_ratio, ratio)
    |> Map.put(:circuit, Glasgow.Circuit.status(q))
  end
end
