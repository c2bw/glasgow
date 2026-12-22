defmodule Glasgow do
  @external_resource "README.md"
  @moduledoc "README.md" |> File.read!() |> String.split("\n", parts: 2) |> List.last()

  @behaviour :logger_handler

  @doc "Wait for queued deliveries and retries to finish. Delivery failures are reported separately."
  @spec flush(atom(), timeout()) :: :ok
  def flush(id \\ :glasgow, timeout \\ 15_000), do: Glasgow.Buffer.flush(id, timeout)

  @impl true
  def log(%{level: level} = event, %{formatter: formatter, config: config} = handler) do
    unless Process.get(:glasgow_internal) || Logger.compare_levels(level, config.level) == :lt do
      config = if is_struct(config, Glasgow.Configuration), do: config, else: struct(Glasgow.Configuration, config)
      Glasgow.Buffer.enqueue(Map.get(handler, :id, :glasgow), config, formatter, event)
    end

    :ok
  end

  @impl true
  def adding_handler(handler_config), do: validate_handler_config(handler_config)

  @impl true
  def changing_config(_setOrUpdate, _old_config, new_config), do: validate_handler_config(new_config)

  @impl true
  def removing_handler(%{id: id}), do: Glasgow.Buffer.remove(id)

  defp validate_handler_config(handler_config) do
    handler_config
    |> validate_callback_config()
    |> case do
      {:ok, validated_config} -> validate_formatter(validated_config)
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_callback_config(handler_config) do
    # Validate the handler configuration and set defaults for missing keys.
    handler_config
    |> Map.get(:config, %{})
    |> Glasgow.Configuration.validate_and_set()
    |> case do
      {:ok, callback_config} -> {:ok, %{handler_config | config: callback_config}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_formatter(handler_config) do
    handler_config
    |> Map.get(:formatter, nil)
    |> case do
      nil ->
        {:error, "formatter configuration is missing"}

      {Logger.Formatter, %Logger.Formatter{}} ->
        {:ok, handler_config}

      {module, _opts} when is_atom(module) and module != Logger.Formatter ->
        if Code.ensure_loaded?(module) and function_exported?(module, :format, 2),
          do: {:ok, handler_config},
          else: {:error, "formatter must implement format/2"}

      _ ->
        {:error, "invalid formatter configuration"}
    end
  end

  @doc """
  Send a single entry to Loki.

  ## Parameters

  * `base_url` - The base URL of the Loki server.
  * `labels` - A list of labels to attach to the log entry.
  * `msg` - The log message.
  * `time` - A datetime or Unix microseconds. Defaults to the current time.
  * `opts` - Optional `:org_id`, `:auth`, `:headers`, `:http_options` and `:max_retries`.
  """
  @spec send(String.t(), list(), String.t(), DateTime.t() | NaiveDateTime.t() | integer() | nil, keyword()) ::
          :ok | {:error, non_neg_integer(), term()}
  def send(base_url, labels, msg, time \\ nil, opts \\ []) when is_binary(base_url) and is_binary(msg) do
    settings = opts |> Map.new() |> Map.merge(%{url: base_url, labels: labels})

    case Glasgow.Configuration.validate_and_set(settings) do
      {:ok, config} ->
        timestamp = if is_nil(time), do: Glasgow.Timestamp.now(), else: Glasgow.Timestamp.from(time)

        Glasgow.Loki.Request.entry(msg, timestamp)
        |> Glasgow.Loki.Request.from_entry(labels)
        |> Glasgow.Loki.Client.push(base_url, Glasgow.Configuration.client_options(config))

      {:error, reason} ->
        {:error, 400, reason}
    end
  end
end
