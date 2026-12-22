defmodule GlasgowBench do
  alias Glasgow.Loki.{Batch, Request}
  alias Glasgow.Timestamp

  # Compare BEAM work on the same VM rather than timing the CI runner.
  def packing do
    labels = ~s({app="bench"})
    entries = for i <- 1..1000, do: Request.entry(String.duplicate("x", 240), Timestamp.from(i))
    rows = Enum.map(entries, &{labels, &1, nil})

    baseline = fn ->
      %Logproto.StreamAdapter{labels: labels, entries: entries}
      |> Request.push_request()
      |> Logproto.PushRequest.encode()
    end

    target = fn ->
      {[], batches} = Batch.split(rows, 8192)
      true = length(batches) in 30..35
    end

    ratio = reductions(target) / reductions(baseline)
    IO.puts("Packing / single protobuf encode reductions = #{Float.round(ratio, 2)}")
    if ratio > 4, do: raise("byte-limited packing exceeded its CPU budget")
  end

  defp reductions(fun) do
    fun.()

    samples =
      for _ <- 1..7 do
        :erlang.garbage_collect()
        {:reductions, before} = Process.info(self(), :reductions)
        fun.()
        {:reductions, after_count} = Process.info(self(), :reductions)
        after_count - before
      end

    Enum.at(Enum.sort(samples), 3)
  end

  def soak(seconds) do
    config = %{
      url: "http://localhost",
      labels: [{"app", "bench"}],
      max_buffer_size: 5000,
      max_batch_bytes: 8192,
      transport: fn _ -> {:ok, %Req.Response{status: 204}} end
    }

    {:ok, h} = Glasgow.adding_handler(%{id: :soak, config: config, formatter: Logger.Formatter.new(format: "$message")})
    cycle(h)
    first = memory()
    until = System.monotonic_time(:second) + seconds

    cycles =
      Stream.repeatedly(fn -> cycle(h) end)
      |> Enum.reduce_while(1, fn _, n ->
        if System.monotonic_time(:second) >= until, do: {:halt, n + 1}, else: {:cont, n + 1}
      end)

    %{queued: 0, in_flight: 0, failed: 0, dropped: 0, delivered: count} = Glasgow.stats(:soak)
    true = count == 1000 * cycles
    growth = memory() - first
    IO.inspect(%{events: count, retained_growth_bytes: growth})
    if growth > 4 * 1024 * 1024, do: raise("buffer retained more than 4 MiB after draining")
    Glasgow.removing_handler(h)
  end

  defp cycle(handler) do
    1..1000
    |> Task.async_stream(
      fn i ->
        Glasgow.log(%{level: :info, msg: {:string, "benchmark #{i}"}, meta: %{time: System.system_time(:microsecond)}}, handler)
      end,
      max_concurrency: 16
    )
    |> Enum.each(fn {:ok, :ok} -> :ok end)

    Glasgow.flush(handler.id)
  end

  defp memory do
    [{pid, q}] = Registry.lookup(Glasgow.Registry, :soak)
    :erlang.garbage_collect(pid)
    bytes = (:ets.info(q.events, :memory) + :ets.info(q.counters, :memory)) * :erlang.system_info(:wordsize)
    {:memory, heap} = Process.info(pid, :memory)
    heap + bytes
  end
end

GlasgowBench.packing()
GlasgowBench.soak(String.to_integer(System.get_env("SOAK_SECONDS", "30")))
