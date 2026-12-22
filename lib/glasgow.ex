defmodule Glasgow do
  @moduledoc """
  Forwards Elixir Logger events to Grafana Loki through an OTP handler.

  Register the handler once at startup as described in the
  [configuration guide](configuration.md). Each handler ID owns a bounded
  queue. Workers format and send batches asynchronously. A full queue
  discards the oldest waiting event by default.

  Use `flush/2` to wait for queued work and `send/5` to push a single line
  synchronously. See [operations](operations.md) for failure handling,
  delivery guarantees and Telemetry.
  """

  @typedoc "A Loki stream label with a unique name and a string value."
  @type label :: {String.t(), String.t()}

  @typedoc "Unix microseconds, a datetime, or nil for the current time. Naive datetimes use UTC."
  @type timestamp :: integer() | DateTime.t() | NaiveDateTime.t() | nil

  @typedoc "HTTP and retry options for direct delivery."
  @type send_option ::
          {:org_id, String.t()}
          | {:auth, {:basic | :bearer, String.t()}}
          | {:headers, [{String.t(), String.t()}]}
          | {:http_options, keyword()}
          | {:max_retries, non_neg_integer()}

  @behaviour :logger_handler

  @doc """
  Requests immediate dispatch of pending events and waits for earlier work.

  Defaults to handler `:glasgow` and a 15,000 ms timeout. Pass `:infinity`
  to wait without a deadline. A timeout exits the caller. Delivery can continue.

  Returns `:ok` when processing finishes or no buffer exists for the ID.
  Failed deliveries also finish processing. Check Telemetry or `on_failure`
  for the outcome. Calling this inside a delivery callback can deadlock.

  ## Examples

      Glasgow.flush()
      Glasgow.flush(:audit, 30_000)
  """
  @spec flush(atom(), timeout()) :: :ok
  def flush(id \\ :glasgow, timeout \\ 15_000), do: Glasgow.Buffer.flush(id, timeout)

  @doc """
  Returns a snapshot of a handler's local buffer, or `nil` before startup.

  `queued` and `capacity` count waiting events. `queued_bytes` is an estimate
  available when `max_buffer_bytes` is enabled. `in_flight` counts active
  workers. `delivered`, `failed` and `dropped` count entries, while `retries`
  counts additional HTTP attempts. `last_success` is a UTC datetime or `nil`.

  These counters reset when the buffer restarts. Concurrent changes may be
  visible between fields. See the [operations guide](operations.md).
  """
  @spec stats(atom()) :: map() | nil
  def stats(id \\ :glasgow), do: Glasgow.Buffer.stats(id)

  @doc "Local delivery health from recent outcomes, circuit state and queue utilization. Performs no network request."
  @spec health(atom()) :: map()
  def health(id \\ :glasgow) do
    case stats(id) do
      nil ->
        %{status: :idle}

      metrics ->
        ratio = metrics.queued / max(metrics.capacity, 1)
        status = if ratio >= 0.9 or metrics.circuit != :closed or metrics.consecutive_failures > 0, do: :degraded, else: :healthy
        Map.merge(metrics, %{status: status, queue_utilization: ratio})
    end
  end

  @doc "Formats local counters for a Prometheus text endpoint. Returns an empty string before startup."
  @spec prometheus(atom()) :: String.t()
  def prometheus(id \\ :glasgow) do
    case stats(id) do
      nil -> ""
      metrics -> Glasgow.Metrics.render(id, metrics)
    end
  end

  @doc "Updates selected config keys on a registered Glasgow handler. Already admitted events retain their config."
  @spec configure(atom(), map()) :: :ok | {:error, term()}
  def configure(id \\ :glasgow, changes) when is_map(changes) do
    with {:ok, c} <- handler_config(id) do
      :logger.update_handler_config(id, :config, Map.merge(Map.from_struct(c), changes))
    end
  end

  @doc """
  Synchronously replay stored entries using the registered handler's current
  credentials. The source is `:pending` or `:dead`. Retry `{:error, :busy}` when
  producers are quiet. A lost acknowledgement can cause duplicate ingestion.
  """
  @spec replay(atom(), :pending | :dead) :: map() | {:error, term()}
  def replay(id \\ :glasgow, source \\ :pending) when source in [:pending, :dead] do
    with {:ok, c} <- handler_config(id), do: internal(fn -> Glasgow.Buffer.replay(id, c, source) end)
  end

  defp handler_config(id) do
    case :logger.get_handler_config(id) do
      {:ok, %{module: __MODULE__, config: config}} -> {:ok, config}
      _ -> {:error, :unknown_handler}
    end
  end

  @impl true
  def log(%{level: level} = event, %{formatter: formatter, config: config} = handler) do
    unless Process.get(:glasgow_internal) || Logger.compare_levels(level, config.level) == :lt do
      config = if is_struct(config, Glasgow.Configuration), do: config, else: struct(Glasgow.Configuration, config)
      internal(fn -> Glasgow.Buffer.enqueue(Map.get(handler, :id, :glasgow), config, formatter, event) end)
    end

    :ok
  end

  # Admission and replay can call user code on the caller's process.
  defp internal(fun) do
    previous = Process.put(:glasgow_internal, true)

    try do
      fun.()
    after
      if is_nil(previous), do: Process.delete(:glasgow_internal), else: Process.put(:glasgow_internal, previous)
    end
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

  defp valid_json_options?(%{metadata: keys} = opts) when map_size(opts) == 1 and is_list(keys), do: Enum.all?(keys, &is_atom/1)
  defp valid_json_options?(opts), do: opts == %{}

  defp validate_formatter(%{formatter: {Glasgow.JSONFormatter, opts}} = handler_config) do
    if valid_json_options?(opts),
      do: {:ok, handler_config},
      else: {:error, "JSON formatter expects a map with optional metadata keys"}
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
  Sends one line synchronously, bypassing Logger and the handler queue.

  Pass a base URL without the push path and a list of `t:label/0` pairs.
  The optional `time` defaults to now. Integer values are Unix microseconds.
  See `t:send_option/0` for the supported options.

  Returns `:ok` for HTTP 204 or `{:error, status, reason}` on failure.
  Invalid configuration uses status 400. Transport failures return
  `{:error, 500, {:transport, reason}}` and other client errors use
  `{:error, 500, {:client, error}}`. HTTP errors retain their response body.
  Transient failures can trigger retries, so the caller may block across
  several attempts. Use `max_retries: 0` for a single attempt.

  ## Examples

      Glasgow.send("http://localhost:3100", [{"app", "checkout"}], "ready")

      Glasgow.send("http://localhost:3100", [{"app", "checkout"}], "ready",
        nil, org_id: "demo", max_retries: 0)

      iex> Glasgow.send("invalid", [{"app", "checkout"}], "ready")
      {:error, 400, "invalid url, expected an HTTP or HTTPS base URL"}
  """
  @spec send(String.t(), [label()], String.t(), timestamp(), [send_option()]) ::
          :ok | {:error, non_neg_integer(), term()}
  def send(base_url, labels, msg, time \\ nil, opts \\ []) when is_binary(base_url) and is_binary(msg) do
    if Keyword.keyword?(opts) do
      send_line(base_url, labels, msg, time, opts)
    else
      {:error, 400, "expected a keyword list of send options"}
    end
  end

  defp send_line(base_url, labels, msg, time, opts) do
    settings = opts |> Map.new() |> Map.merge(%{url: base_url, labels: labels})

    with :ok <- Glasgow.Configuration.known_keys(Keyword.keys(opts), [:org_id, :auth, :headers, :http_options, :max_retries]),
         {:ok, config} <- Glasgow.Configuration.validate_and_set(settings),
         true <- Enum.all?(labels, fn {_, value} -> is_binary(value) end) do
      timestamp = if is_nil(time), do: Glasgow.Timestamp.now(), else: Glasgow.Timestamp.from(time)

      Glasgow.Loki.Request.entry(msg, timestamp)
      |> Glasgow.Loki.Request.from_entry(labels)
      |> Glasgow.Loki.Client.push(base_url, Glasgow.Configuration.client_options(config))
    else
      false -> {:error, 400, "direct sends require string label values"}
      {:error, reason} -> {:error, 400, reason}
    end
  end
end
