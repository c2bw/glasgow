defmodule Glasgow.Configuration do
  @moduledoc false
  alias Glasgow.Configuration.{HTTP, Delivery, Labels, Policy}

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
            circuit_breaker: nil,
            redact: [],
            redactor: nil,
            sampling: %{},
            trace_context: nil,
            spool_dir: nil,
            dead_letter: false,
            transport: nil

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
         :ok <- Delivery.validate_level(config.level),
         :ok <- Labels.validate_metadata(config.metadata),
         :ok <- validate_url(config.url),
         :ok <- validate_labels(config.labels),
         :ok <- Delivery.validate_delivery(config),
         :ok <- Delivery.validate_limits(config),
         :ok <- HTTP.validate(config),
         :ok <- Policy.validate(config) do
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

  defdelegate client_options(config), to: HTTP
  defdelegate validate_labels(labels), to: Labels
  defdelegate validate_url(url), to: HTTP
  defdelegate valid_name?(key), to: Labels
end
