defmodule Glasgow.Configuration do
  @moduledoc false
  defstruct level: :info,
            metadata: [],
            url: nil,
            labels: [],
            batch_size: 100,
            flush_interval: 1000,
            max_buffer_size: 10_000,
            max_concurrency: 1,
            overflow: :drop_oldest,
            max_retries: 3,
            on_failure: nil,
            structured_metadata: [],
            org_id: nil,
            auth: nil,
            headers: [],
            http_options: [],
            shutdown_timeout: 15_000,
            max_buffer_bytes: :infinity,
            max_batch_bytes: :infinity,
            max_line_bytes: :infinity,
            oversized_line: :truncate,
            tenant_route: nil,
            circuit_breaker: nil

  @type t :: %__MODULE__{
          level: Logger.level(),
          metadata: list(atom()) | :all,
          url: String.t(),
          labels: list()
        }

  @doc """
  Validates the user configuration for the Glasgow handler.

  Set defaults for missing keys.
  """
  @spec validate_and_set(map()) :: {:ok, t()} | {:error, String.t()}
  def validate_and_set(config) when is_map(config) do
    fields = Map.keys(Map.from_struct(%__MODULE__{}))

    with :ok <- known_keys(Map.keys(Map.delete(config, :__struct__)), fields),
         config = struct(__MODULE__, Map.delete(config, :__struct__)),
         :ok <- validate_level(config.level),
         :ok <- validate_metadata(config.metadata),
         :ok <- validate_url(config.url),
         :ok <- validate_labels(config.labels),
         :ok <- validate_delivery(config),
         :ok <- validate_limits(config),
         :ok <- validate_http(config) do
      {:ok, config}
    end
  end

  def validate_and_set(_), do: {:error, "configuration must be a map"}

  def known_keys(keys, allowed) do
    case Enum.reject(keys, &(&1 in allowed)) do
      [] ->
        :ok

      [key | _] ->
        score = fn field -> String.jaro_distance(inspect(key), inspect(field)) end
        closest = Enum.max_by(allowed, score)
        hint = if score.(closest) >= 0.8, do: ". Did you mean #{inspect(closest)}?", else: ""
        {:error, "Unknown option #{inspect(key)}#{hint}"}
    end
  end

  defp validate_limits(c) do
    cond do
      c.shutdown_timeout not in 1..4_294_967_295 ->
        {:error, "invalid shutdown_timeout"}

      not Enum.all?([c.max_buffer_bytes, c.max_batch_bytes, c.max_line_bytes], &(&1 == :infinity or (is_integer(&1) and &1 > 0))) ->
        {:error, "byte limits must be positive integers or :infinity"}

      c.oversized_line not in [:truncate, :drop] ->
        {:error, "invalid oversized_line"}

      not valid_route?(c.tenant_route) ->
        {:error, "invalid tenant_route"}

      not valid_breaker?(c.circuit_breaker) ->
        {:error, "invalid circuit_breaker"}

      true ->
        :ok
    end
  end

  defp valid_route?(nil), do: true

  defp valid_route?({key, routes}) when is_atom(key) and is_map(routes) and map_size(routes) > 0 do
    Enum.all?(routes, fn {_, org} -> header_value?(org) end)
  end

  defp valid_route?(_), do: false

  defp valid_breaker?(nil), do: true

  defp valid_breaker?(%{threshold: n, cooldown: ms} = opts) do
    map_size(opts) == 2 and is_integer(n) and n > 0 and is_integer(ms) and ms > 0
  end

  defp valid_breaker?(_), do: false

  defp valid_retries?(n), do: is_integer(n) and n >= 0
  defp valid_callback?(f), do: is_nil(f) or is_function(f, 2)

  defp validate_delivery(config) do
    positive = [:batch_size, :flush_interval, :max_buffer_size, :max_concurrency]

    cond do
      Enum.any?(positive, fn key ->
        value = Map.fetch!(config, key)
        not is_integer(value) or value <= 0
      end) ->
        {:error, "batch_size, flush_interval, max_buffer_size and max_concurrency must be positive integers"}

      config.flush_interval > 4_294_967_295 ->
        {:error, "flush_interval too large"}

      not valid_keys?(config.structured_metadata) ->
        {:error, "invalid structured_metadata"}

      config.overflow not in [:drop_oldest, :drop_newest] ->
        {:error, "invalid overflow policy"}

      not valid_retries?(config.max_retries) ->
        {:error, "invalid max_retries"}

      not valid_callback?(config.on_failure) ->
        {:error, "on_failure must have arity 2"}

      true ->
        :ok
    end
  end

  defp valid_keys?(keys) do
    is_list(keys) and Enum.all?(keys, &(is_atom(&1) and valid_name?(Atom.to_string(&1))))
  end

  defp validate_http(config) do
    cond do
      config.org_id != nil and not header_value?(config.org_id) ->
        {:error, "invalid org_id"}

      not valid_auth?(config.auth) ->
        {:error, "invalid auth"}

      not is_list(config.headers) or not Enum.all?(config.headers, &valid_header?/1) ->
        {:error, "invalid headers"}

      not Keyword.keyword?(config.http_options) or not Enum.all?(config.http_options, &valid_option?/1) ->
        {:error, "invalid http_options"}

      true ->
        :ok
    end
  end

  defp valid_auth?(nil), do: true
  defp valid_auth?({kind, value}) when kind in [:basic, :bearer], do: header_value?(value)
  defp valid_auth?(_), do: false

  defp valid_option?({:connect_options, opts}), do: Keyword.keyword?(opts)
  defp valid_option?({:finch, name}), do: is_atom(name) and not is_nil(name)
  defp valid_option?({key, value}) when key in [:receive_timeout, :pool_timeout], do: is_integer(value) and value > 0
  defp valid_option?(_), do: false

  defp valid_header?({key, value}) when is_binary(key) do
    Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, key) and
      String.downcase(key) not in ~w(content-length transfer-encoding host content-type x-scope-orgid authorization) and
      header_value?(value)
  end

  defp valid_header?(_), do: false

  defp header_value?(value), do: is_binary(value) and value != "" and not String.contains?(value, ["\r", "\n", <<0>>])

  def client_options(config) do
    [
      org_id: config.org_id,
      auth: config.auth,
      headers: config.headers,
      max_retries: config.max_retries,
      http_options: config.http_options
    ]
  end

  def validate_url(url) do
    with true <- is_binary(url) and String.valid?(url),
         {:ok, %URI{scheme: scheme, host: host, port: port, query: nil, fragment: nil, userinfo: nil}} <- URI.new(url),
         true <- scheme in ["http", "https"] and host not in [nil, ""] and port in 1..65_535 do
      :ok
    else
      _ -> {:error, "invalid url, expected an HTTP or HTTPS base URL"}
    end
  end

  def valid_name?(key), do: is_binary(key) and Regex.match?(~r/\A[a-zA-Z_][a-zA-Z0-9_]*\z/, key)

  defp label_value?({:event, :level}), do: true
  defp label_value?({:metadata, key}), do: is_atom(key)

  defp label_value?({:metadata, key, allowed}) do
    is_atom(key) and is_list(allowed) and allowed != [] and Enum.all?(allowed, &(is_binary(&1) and String.valid?(&1)))
  end

  defp label_value?(value), do: is_binary(value) and String.valid?(value)

  def validate_labels([]), do: {:error, "at least one label is required"}

  def validate_labels(labels) do
    valid =
      is_list(labels) and
        Enum.all?(labels, fn
          {key, value} -> valid_name?(key) and label_value?(value)
          _ -> false
        end)

    cond do
      not valid -> {:error, "labels must be a list of binary {key, value} tuples with valid label names"}
      Enum.uniq_by(labels, &elem(&1, 0)) != labels -> {:error, "duplicate label names"}
      true -> :ok
    end
  end

  defp validate_metadata(:all), do: :ok
  defp validate_metadata(other) when not is_list(other), do: {:error, "metadata must be a list of atoms or :all"}

  defp validate_metadata(metadata) when is_list(metadata) do
    metadata
    |> Enum.all?(fn m -> is_atom(m) end)
    |> case do
      true -> :ok
      false -> {:error, "metadata must be a list of atoms or :all"}
    end
  end

  defp validate_level(level) when is_atom(level), do: valid_level?(level)
  defp validate_level(level), do: {:error, "invalid log level: #{inspect(level)}"}

  defp valid_level?(level) do
    Logger.levels()
    |> Enum.member?(level)
    |> case do
      true -> :ok
      false -> {:error, "invalid log level: #{inspect(level)}"}
    end
  end
end
