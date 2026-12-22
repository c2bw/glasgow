defmodule Glasgow.Buffer do
  @moduledoc false
  use GenServer, restart: :transient, shutdown: 15_000

  defstruct [:id, :timer, queue: :queue.new(), size: 0, seq: 0, due: 0, tasks: %{}, waiters: []]

  def start_link(id), do: GenServer.start_link(__MODULE__, id, name: name(id))
  defp name(id), do: {:via, Registry, {Glasgow.Registry, id}}

  def enqueue(id, config, formatter, event) do
    if !Process.whereis(Glasgow.Registry), do: exit(:noproc)
    pid = GenServer.whereis(name(id)) || start(id)
    GenServer.call(pid, {:enqueue, config, formatter, event})
  catch
    :exit, _ -> drop(id, :unavailable)
  end

  defp start(id) do
    case DynamicSupervisor.start_child(Glasgow.Buffers, {__MODULE__, id}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
      {:error, reason} -> exit(reason)
    end
  end

  def flush(id, timeout) do
    case GenServer.whereis(name(id)) do
      nil -> :ok
      pid -> GenServer.call(pid, :flush, timeout)
    end
  end

  def remove(id) do
    if Process.whereis(Glasgow.Registry) do
      if pid = GenServer.whereis(name(id)), do: DynamicSupervisor.terminate_child(Glasgow.Buffers, pid)
    end

    :ok
  end

  @impl true
  def init(id) do
    Process.flag(:trap_exit, true)
    Process.put(:glasgow_internal, true)
    {:ok, %__MODULE__{id: id}}
  end

  @impl true
  def handle_call({:enqueue, config, formatter, event}, _from, state) do
    state =
      cond do
        state.size < config.max_buffer_size ->
          insert(state, config, formatter, event)

        config.overflow == :drop_newest ->
          drop(state.id, :drop_newest)
          state

        true ->
          drop(state.id, :drop_oldest)
          insert(%{state | queue: :queue.drop(state.queue), size: state.size - 1}, config, formatter, event)
      end

    {:reply, :ok, dispatch(state)}
  end

  def handle_call(:flush, from, state) do
    {:noreply, dispatch(%{state | due: state.seq, waiters: [{state.seq, from} | state.waiters]})}
  end

  defp insert(state, config, formatter, event) do
    item = {state.seq + 1, config, formatter, event}
    %{state | queue: :queue.in(item, state.queue), size: state.size + 1, seq: state.seq + 1}
  end

  @impl true
  def handle_info({:timeout, timer, :flush}, %{timer: timer} = state) do
    {:noreply, dispatch(%{state | timer: nil, due: state.seq})}
  end

  def handle_info({:timeout, _, :flush}, state), do: {:noreply, state}

  def handle_info({ref, _result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, dispatch(%{state | tasks: Map.delete(state.tasks, ref)})}
  end

  def handle_info({:DOWN, ref, :process, _, _reason}, state) do
    {_, count} = Map.fetch!(state.tasks, ref)
    drop(state.id, :worker_exit, count)
    {:noreply, dispatch(%{state | tasks: Map.delete(state.tasks, ref)})}
  end

  defp dispatch(state) do
    case :queue.peek(state.queue) do
      :empty ->
        notify(cancel_timer(state), state.seq + 1)

      {:value, {first, config, _, _}} ->
        state = notify(state, first)

        cond do
          map_size(state.tasks) >= config.max_concurrency ->
            schedule(state, config)

          state.size >= config.batch_size or first <= state.due ->
            state |> launch(first, config) |> dispatch()

          true ->
            schedule(state, config)
        end
    end
  end

  defp launch(state, first, config) do
    state = cancel_timer(state)
    {batch, queue} = take(state.queue, config, config.batch_size, [])
    id = state.id

    task =
      Task.Supervisor.async_nolink(Glasgow.TaskSupervisor, fn ->
        Process.put(:glasgow_internal, true)
        Glasgow.Log.deliver(id, config, batch)
      end)

    count = length(batch)
    %{state | queue: queue, size: state.size - count, tasks: Map.put(state.tasks, task.ref, {first, count})}
  end

  # Never send queued events with credentials or labels from a newer configuration.
  defp take(queue, _, 0, acc), do: {Enum.reverse(acc), queue}

  defp take(queue, config, left, acc) do
    case :queue.out(queue) do
      {{:value, {_, ^config, formatter, event}}, rest} -> take(rest, config, left - 1, [{formatter, event} | acc])
      _ -> {Enum.reverse(acc), queue}
    end
  end

  defp schedule(%{timer: nil} = state, config), do: %{state | timer: :erlang.start_timer(config.flush_interval, self(), :flush)}
  defp schedule(state, _), do: state

  defp cancel_timer(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: nil}
  end

  # A flush waits only for events accepted before its call, including in-flight batches.
  defp notify(%{waiters: []} = state, _), do: state

  defp notify(state, first) do
    earliest = Enum.reduce(state.tasks, first, fn {_, {seq, _}}, acc -> min(seq, acc) end)
    {done, pending} = Enum.split_with(state.waiters, fn {seq, _} -> seq < earliest end)
    for {_, from} <- done, do: GenServer.reply(from, :ok)
    %{state | waiters: pending}
  end

  defp drop(id, reason, count \\ 1), do: :telemetry.execute([:glasgow, :drop], %{count: count}, %{handler: id, reason: reason})

  @impl true
  def terminate(reason, state) when reason in [:normal, :shutdown], do: drain(dispatch(%{state | due: state.seq}))
  def terminate(_, _), do: :ok

  defp drain(%{tasks: tasks}) when map_size(tasks) == 0, do: :ok

  defp drain(state) do
    receive do
      {ref, _} = message when is_reference(ref) ->
        {:noreply, state} = handle_info(message, state)
        drain(state)

      {:DOWN, _, :process, _, _} = message ->
        {:noreply, state} = handle_info(message, state)
        drain(state)
    end
  end
end
