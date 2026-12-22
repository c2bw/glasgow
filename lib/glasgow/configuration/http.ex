defmodule Glasgow.Configuration.HTTP do
  @moduledoc false
  def validate(config) do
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

  def header_value?(value), do: is_binary(value) and value != "" and not String.contains?(value, ["\r", "\n", <<0>>])

  def client_options(config) do
    [
      transport: config.transport,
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
end
