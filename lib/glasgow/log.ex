defmodule Glasgow.Log do
  @moduledoc false
  alias Glasgow.Loki.{Client, Request}

  def deliver(id, config, batch) do
    start = System.monotonic_time()

    entries =
      Enum.flat_map(batch, fn {formatter, event} ->
        try do
          [entry(formatter, event, config)]
        catch
          _, _ ->
            :telemetry.execute([:glasgow, :drop], %{count: 1}, %{handler: id, reason: :format})
            []
        end
      end)

    if entries != [] do
      result = push(entries, config)

      status =
        case result do
          :ok -> 204
          {:error, status, _} -> status
        end

      :telemetry.execute([:glasgow, :push], %{count: length(entries), duration: System.monotonic_time() - start}, %{
        handler: id,
        status: status
      })

      if result != :ok do
        if config.on_failure do
          config.on_failure.(entries, result)
        else
          IO.puts(:stderr, "Glasgow: failed to deliver #{length(entries)} entries (status #{status})")
        end
      end
    end
  end

  defp push(entries, config) do
    entries
    |> Request.stream(config.labels)
    |> Request.push_request()
    |> Client.push(config.url, Glasgow.Configuration.client_options(config))
  rescue
    error -> {:error, 500, error}
  end

  defp entry({formatter, options}, event, config) do
    options = if formatter == Logger.Formatter, do: %{options | metadata: config.metadata}, else: options
    line = formatter.format(event, options) |> IO.chardata_to_string()
    entry = Request.entry(line, Glasgow.Timestamp.from(event.meta.time))

    pairs =
      for {key, value} <- Map.take(event.meta, config.structured_metadata) do
        text = if is_binary(value) and String.valid?(value), do: value, else: inspect(value)
        %Logproto.LabelPairAdapter{name: Atom.to_string(key), value: text}
      end

    %{entry | structuredMetadata: pairs}
  end
end
