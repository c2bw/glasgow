defmodule Glasgow.Log do
  @moduledoc false

  @doc """
    [async] Push the log to Loki.
  """
  def push(event, {formatter, options}, base_url, labels, metadata) do
    Task.Supervisor.start_child(Glasgow.TaskSupervisor, fn ->
      formatter.format(event, %{options | metadata: metadata})
      |> IO.chardata_to_string()
      |> Glasgow.Loki.Request.entry(Glasgow.Timestamp.from(event.meta.time))
      |> Glasgow.Loki.Request.from_entry(labels)
      |> Glasgow.Loki.Client.push(base_url)
      |> case do
        :ok -> :ok
        {:error, status, error} -> IO.puts("Glasgow: Failed to send log to Loki: #{status}: #{inspect(error)}")
      end
    end)
  end
end
