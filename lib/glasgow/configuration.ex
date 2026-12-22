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
            http_options: []

  @type t :: %__MODULE__{
          level: Logger.level(),
          metadata: list(atom()) | :all,
          url: String.t(),
          labels: [{String.t(), String.t()}]
        }

  @doc """
  Validates the user configuration for the Glasgow handler.

  Set defaults for missing keys.
  """
  @spec validate_and_set(map()) :: {:ok, t()} | {:error, String.t()}
  def validate_and_set(config) when is_map(config) do
    config = struct(__MODULE__, Map.delete(config, :__struct__))

    with :ok <- validate_level(config.level),
         :ok <- validate_metadata(config.metadata),
         :ok <- validate_url(config.url),
         :ok <- validate_labels(config.labels),
         :ok <- validate_delivery(config),
         :ok <- validate_http(config) do
      {:ok, config}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  def validate_and_set(_), do: {:error, "configuration must be a map"}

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

      not is_integer(config.max_retries) or config.max_retries < 0 ->
        {:error, "invalid max_retries"}

      not is_nil(config.on_failure) and not is_function(config.on_failure, 2) ->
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
         true <- scheme in ["http", "https"] and host not in [nil, ""] and port in 1..65535 do
      :ok
    else
      _ -> {:error, "invalid url, expected an HTTP or HTTPS base URL"}
    end
  end

  def valid_name?(key), do: is_binary(key) and Regex.match?(~r/\A[a-zA-Z_][a-zA-Z0-9_]*\z/, key)

  def validate_labels(labels) do
    valid =
      is_list(labels) and
        Enum.all?(labels, fn
          {key, value} -> valid_name?(key) and is_binary(value) and String.valid?(value)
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

  defp validate_level(level) when is_atom(level), do: is_valid_level(level)
  defp validate_level(level), do: {:error, "invalid log level: #{inspect(level)}"}

  defp is_valid_level(level) do
    Logger.levels()
    |> Enum.member?(level)
    |> case do
      true -> :ok
      false -> {:error, "invalid log level: #{inspect(level)}"}
    end
  end
end
