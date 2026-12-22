defmodule Glasgow.Queue do
  @moduledoc false

  # Owned by the buffer. Producers reserve both limits in one ETS operation.
  # Only a single wake-up signal is outstanding, even if dispatch is suspended.
  def new(id) do
    events = :ets.new(:events, [:ordered_set, :public])
    counters = :ets.new(:counters, [:set, :public, write_concurrency: true])
    :ets.insert(counters, {:size, 0, 0})
    %{id: id, events: events, counters: counters, owner: self()}
  end

  def put(q, config, formatter, event) do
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
    update = [{{:size, :"$1", :"$2"}, guards, [{{:size, {:+, :"$1", 1}, {:+, :"$2", bytes}}}]}]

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
        :ets.update_counter(q.counters, :size, [{2, -1}, {3, -bytes}])
        item

      [] ->
        nil
    end
  end

  def first(q), do: :ets.first_lookup(q.events)

  def inc(q, key, amount), do: :ets.update_counter(q.counters, key, amount, {key, 0})

  def drop(q, reason, count \\ 1) do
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
    [{:size, count, bytes}] = :ets.lookup(q.counters, :size)

    {capacity, limit} =
      case :ets.lookup(q.counters, :limits) do
        [{_, cap, max_bytes, _}] -> {cap, max_bytes}
        [] -> {0, :infinity}
      end

    %{queued: count, capacity: capacity, queued_bytes: if(limit != :infinity, do: bytes)}
  end

  def stats(q) do
    values =
      for key <- [:in_flight, :delivered, :failed, :retries, :dropped], into: %{} do
        {key, :ets.lookup_element(q.counters, key, 2, 0)}
      end

    Map.merge(depth(q), values) |> Map.put(:last_success, :ets.lookup_element(q.counters, :last_success, 2, nil))
  end
end
