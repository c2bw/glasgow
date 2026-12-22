defmodule Glasgow.Buffer do
  @moduledoc false
  use GenServer, restart: :transient, shutdown: :infinity
  alias Glasgow.Queue

  defstruct [:queue, :timer, due: 0, tasks: %{}, waiters: %{}]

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

  def replay(_, %{spool_dir: nil}, _), do: {:error, :disabled}
  def replay(id, config, source), do: Glasgow.Spool.replay(lookup(id) || start(id), config, source)

  def enqueue(id, config, formatter, event) do
    q = lookup(id) || start(id)

    with {:ok, routed} <- route(config, event),
         {:ok, clean} <- Glasgow.Policy.apply_event(config, event) do
      Glasgow.Spool.enqueue(q, routed, formatter, clean)
    else
      {:error, :sampled} ->
        Queue.inc(q, :sampled, 1)
        Queue.emit(q, :sample, %{count: 1}, %{level: event.level})

      {:error, reason} ->
        Queue.drop(q, reason)
    end
  catch
    kind, reason when kind == :exit or reason == :badarg or is_struct(reason, ArgumentError) ->
      :telemetry.execute([:glasgow, :drop], %{count: 1}, %{handler: id, reason: :unavailable})
  end

  defp route(%{tenant_route: nil} = c, _), do: {:ok, c}

  defp route(%{tenant_route: {field, routes}} = c, event) do
    with {:ok, key} <- Map.fetch(event.meta, field),
         {:ok, org} <- Map.fetch(routes, key) do
      {:ok, %{c | org_id: org}}
    else
      _ -> {:error, :tenant}
    end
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
      token = make_ref()

      try do
        GenServer.call(q.owner, {:flush, Queue.marker(), token}, timeout)
      catch
        :exit, reason ->
          send(q.owner, {:cancel_flush, token})
          exit(reason)
      end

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

    Process.send_after(self(), :recover, 1_000)

    case Registry.register(Glasgow.Registry, id, q) do
      {:ok, _} -> {:ok, %__MODULE__{queue: q}}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:flush, seq, token}, {caller, _} = from, state) do
    waiter = {seq, from, Process.monitor(caller)}
    {:noreply, dispatch(%{state | due: max(seq, state.due), waiters: Map.put(state.waiters, token, waiter)})}
  end

  @impl true
  def handle_info({:cancel_flush, token}, state) do
    {:noreply, forget(state, token)}
  end

  def handle_info(:recover, state) do
    Queue.recover(state.queue)
    Process.send_after(self(), :recover, 1_000)
    {:noreply, dispatch(state)}
  end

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
    if Map.has_key?(state.tasks, ref) do
      {:noreply, complete(state, ref)}
    else
      {:noreply, %{state | waiters: Map.reject(state.waiters, fn {_, {_, _, monitor}} -> monitor == ref end)}}
    end
  end

  defp complete(state, ref) do
    {_, count, pid} = Map.fetch!(state.tasks, ref)
    Queue.finish_worker(state.queue, pid, count, :worker_exit)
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
            Glasgow.Log.deliver(Map.put(q, :worker, self()), config, batch)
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

  defp forget(state, token) do
    case Map.pop(state.waiters, token) do
      {nil, _} ->
        state

      {{_, _, ref}, rest} ->
        Process.demonitor(ref, [:flush])
        %{state | waiters: rest}
    end
  end

  defp notify(state, _) when map_size(state.waiters) == 0, do: state

  defp notify(state, first) do
    earliest = Enum.reduce(state.tasks, first, fn {_, {seq, _, _}}, acc -> min(seq, acc) end)

    Enum.reduce(state.waiters, state, fn
      {token, {seq, from, _}}, acc when seq < earliest ->
        GenServer.reply(from, :ok)
        forget(acc, token)

      _, acc ->
        acc
    end)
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
        for {ref, {_, count, pid}} <- state.tasks do
          Process.exit(pid, :kill)

          receive do
            {:DOWN, ^ref, :process, _, _} -> Queue.finish_worker(state.queue, pid, count, :shutdown_timeout)
          end
        end

        Queue.drop(state.queue, :shutdown_timeout, :ets.info(state.queue.events, :size))
    end
  end

  defp resume(state, message, deadline) do
    {:noreply, state} = handle_info(message, state)
    drain(state, deadline)
  end
end
