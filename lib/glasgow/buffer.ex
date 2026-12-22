defmodule Glasgow.Buffer do
  @moduledoc false
  use GenServer, restart: :transient, shutdown: :infinity
  alias Glasgow.Queue

  defstruct [:queue, :timer, due: 0, tasks: %{}, waiters: []]

  def start_link(id), do: GenServer.start_link(__MODULE__, id)

  defp lookup(id) do
    case Registry.lookup(Glasgow.Registry, id) do
      [{_, q}] -> q
      [] -> nil
    end
  end

  def stats(id) do
    if q = lookup(id), do: Queue.stats(q)
  rescue
    ArgumentError -> nil
  end

  def enqueue(id, config, formatter, event) do
    q = lookup(id) || start(id)

    case config.tenant_route do
      nil ->
        Queue.put(q, config, formatter, event)

      {field, routes} ->
        with {:ok, value} <- Map.fetch(event.meta, field),
             {:ok, org} <- Map.fetch(routes, value) do
          Queue.put(q, %{config | org_id: org}, formatter, event)
        else
          _ -> Queue.drop(q, :tenant)
        end
    end
  catch
    kind, reason when kind == :exit or reason == :badarg or is_struct(reason, ArgumentError) ->
      :telemetry.execute([:glasgow, :drop], %{count: 1}, %{handler: id, reason: :unavailable})
  end

  defp start(id) do
    case DynamicSupervisor.start_child(Glasgow.Buffers, {__MODULE__, id}) do
      {:ok, _} -> lookup(id)
      {:error, {:already_registered, _}} -> lookup(id)
      {:error, reason} -> exit(reason)
    end || exit(:noproc)
  end

  def flush(id, timeout) do
    started = System.monotonic_time()

    if q = lookup(id) do
      GenServer.call(q.owner, {:flush, Queue.marker()}, timeout)
      Queue.emit(q, :flush, %{duration: System.monotonic_time() - started})
    end

    :ok
  end

  def remove(id) do
    q = Process.whereis(Glasgow.Registry) && lookup(id)

    if q do
      DynamicSupervisor.terminate_child(Glasgow.Buffers, q.owner)
    end

    :ok
  end

  @impl true
  def init(id) do
    Process.flag(:trap_exit, true)
    Process.put(:glasgow_internal, true)
    q = Queue.new(id)

    case Registry.register(Glasgow.Registry, id, q) do
      {:ok, _} -> {:ok, %__MODULE__{queue: q}}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:flush, seq}, from, state) do
    {:noreply, dispatch(%{state | due: max(seq, state.due), waiters: [{seq, from} | state.waiters]})}
  end

  @impl true
  def handle_info(:dispatch, state) do
    :ets.delete(state.queue.counters, :wake)
    {:noreply, dispatch(state)}
  end

  def handle_info({:timeout, timer, :flush}, %{timer: timer} = state) do
    {:noreply, dispatch(%{state | timer: nil, due: Queue.marker()})}
  end

  def handle_info({:timeout, _, :flush}, state), do: {:noreply, state}

  def handle_info({ref, _result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, complete(state, ref)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, state) do
    {_, count, _} = Map.fetch!(state.tasks, ref)
    Queue.drop(state.queue, :worker_exit, count)
    {:noreply, complete(state, ref)}
  end

  defp complete(state, ref) do
    Queue.inc(state.queue, :in_flight, -1)
    dispatch(%{state | tasks: Map.delete(state.tasks, ref)})
  end

  defp dispatch(state) do
    case Queue.first(state.queue) do
      :"$end_of_table" ->
        notify(cancel_timer(state), :infinity)

      {first, [{_, _, {config, _, _}}]} ->
        state = notify(state, first)

        cond do
          map_size(state.tasks) >= config.max_concurrency ->
            schedule(state, config)

          first <= state.due or :ets.info(state.queue.events, :size) >= config.batch_size ->
            state |> launch(first, config) |> dispatch()

          true ->
            schedule(state, config)
        end
    end
  end

  defp launch(state, first, config) do
    q = state.queue

    case take(q, config, config.batch_size, []) do
      [] ->
        state

      batch ->
        task =
          Task.Supervisor.async_nolink(Glasgow.TaskSupervisor, fn ->
            Process.put(:glasgow_internal, true)
            Glasgow.Log.deliver(q, config, batch)
          end)

        Queue.inc(q, :in_flight, 1)
        %{cancel_timer(state) | tasks: Map.put(state.tasks, task.ref, {first, length(batch), task.pid})}
    end
  end

  defp take(_, _, 0, acc), do: Enum.reverse(acc)

  defp take(q, config, left, acc) do
    case Queue.first(q) do
      {key, [{_, _, {^config, _, _}}]} ->
        case Queue.take(q, key) do
          nil -> take(q, config, left, acc)
          {_, formatter, event} -> take(q, config, left - 1, [{formatter, event} | acc])
        end

      _ ->
        Enum.reverse(acc)
    end
  end

  defp schedule(%{timer: nil} = state, config), do: %{state | timer: :erlang.start_timer(config.flush_interval, self(), :flush)}
  defp schedule(state, _), do: state

  defp cancel_timer(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: nil}
  end

  defp notify(%{waiters: []} = state, _), do: state

  defp notify(state, first) do
    earliest = Enum.reduce(state.tasks, first, fn {_, {seq, _, _}}, acc -> min(seq, acc) end)
    {done, pending} = Enum.split_with(state.waiters, fn {seq, _} -> seq < earliest end)
    for {_, from} <- done, do: GenServer.reply(from, :ok)
    %{state | waiters: pending}
  end

  @impl true
  def terminate(reason, state) when reason in [:normal, :shutdown] do
    :ets.insert(state.queue.counters, {:closing})
    timeout = :ets.lookup_element(state.queue.counters, :limits, 4, 15_000)
    deadline = System.monotonic_time(:millisecond) + timeout
    drain(dispatch(%{state | due: :infinity}), deadline)
  end

  def terminate(_, _), do: :ok

  defp drain(%{tasks: tasks}, _) when map_size(tasks) == 0, do: :ok

  defp drain(state, deadline) do
    receive do
      {ref, _} = message when is_reference(ref) -> resume(state, message, deadline)
      {:DOWN, _, :process, _, _} = message -> resume(state, message, deadline)
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        n =
          Enum.reduce(state.tasks, :ets.info(state.queue.events, :size), fn {_, {_, count, pid}}, sum ->
            Process.exit(pid, :kill)
            sum + count
          end)

        Queue.drop(state.queue, :shutdown_timeout, n)
    end
  end

  defp resume(state, message, deadline) do
    {:noreply, state} = handle_info(message, state)
    drain(state, deadline)
  end
end
