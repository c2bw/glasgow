defmodule Glasgow.Loki.Client do
  @moduledoc false
  alias Logproto.PushRequest
  alias Glasgow.Queue

  @api_ready_path "/ready"
  @api_push_path "/loki/api/v1/push"

  @doc """
    Check if Loki server ready.
  """
  @spec ready(String.t()) :: {:ok, non_neg_integer()} | {:error, non_neg_integer(), term()}
  def ready(base_url) do
    Req.new(method: :get, base_url: base_url, url: @api_ready_path)
    |> Req.get()
    |> case do
      {:ok, %Req.Response{status: status}} -> {:ok, status}
      {:error, %Req.TransportError{reason: reason}} -> {:error, 500, {:transport, reason}}
      {:error, err} -> {:error, 500, {:client, err}}
    end
  end

  @doc """
    Send a push request to Loki.
  """
  @spec push(PushRequest.t(), String.t(), Keyword.t()) :: :ok | {:error, non_neg_integer(), term()}
  def push(%PushRequest{} = request, base_url, opts \\ []) do
    push_encoded(PushRequest.encode(request), length(request.streams), base_url, opts)
  end

  def push_encoded(raw, streams, base_url, opts) do
    path = Keyword.get(opts, :path, @api_push_path)
    {:ok, encoded} = Snappyrex.compress(raw, format: :raw)
    queue = opts[:queue]

    if queue do
      Queue.inc(queue, :bytes, byte_size(raw))
      Queue.inc(queue, :compressed_bytes, byte_size(encoded))
      Queue.emit(queue, :batch, %{bytes: byte_size(raw), compressed_bytes: byte_size(encoded), streams: streams})
    end

    opts
    |> Keyword.get(:http_options, [])
    |> Keyword.merge(
      method: :post,
      redirect: false,
      auth: Keyword.get(opts, :auth),
      base_url: base_url,
      url: path,
      headers: headers(opts),
      body: encoded,
      retry: Keyword.get(opts, :retry, fn req, res -> retry(req, res, queue) end),
      max_retries: Keyword.get(opts, :max_retries, 3),
      retry_log_level: false
    )
    |> Req.new()
    |> then(opts[:transport] || (&Req.post/1))
    |> case do
      {:ok, %Req.Response{status: 204}} -> :ok
      {:ok, %Req.Response{status: status, body: body}} -> {:error, status, body}
      {:error, %Req.TransportError{reason: reason}} -> {:error, 500, {:transport, reason}}
      {:error, err} -> {:error, 500, {:client, err}}
    end
  end

  defp headers(opts) do
    opts
    |> Keyword.get(:org_id)
    |> case do
      nil -> []
      org_id -> [{"X-Scope-OrgID", org_id}]
    end
    |> Enum.concat(Keyword.get(opts, :headers, []))
    |> Enum.concat([{"Content-Type", "application/x-protobuf"}])
  end

  defp retry(req, res, queue) do
    attempt = Req.Request.get_private(req, :req_retry_count, 0)

    if attempt < req.options.max_retries and transient?(res) do
      delay = retry_after(res) || backoff(attempt)

      if queue do
        Queue.inc(queue, :retries, 1)
        Queue.emit(queue, :retry, %{attempt: attempt + 1, delay: delay})
      end

      {:delay, delay}
    else
      false
    end
  end

  defp transient?(%Req.Response{status: s}), do: s in [408, 429, 500, 502, 503, 504]
  defp transient?(%Req.TransportError{reason: r}), do: r in [:timeout, :econnrefused, :closed]
  defp transient?(%Req.HTTPError{protocol: :http2, reason: r}), do: r in [:unprocessed, :pool_not_available]
  defp transient?(_), do: false

  defp retry_after(%Req.Response{status: s} = res) when s in [429, 503], do: Req.Response.get_retry_after(res)
  defp retry_after(_), do: nil

  defp backoff(attempt), do: :rand.uniform(100 * Integer.pow(2, min(attempt, 6)))
end
