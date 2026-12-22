defmodule Glasgow.JSONFormatter do
  @moduledoc """
  Formats OTP events as a JSON object with timestamp, level and message.

  Use `formatter: {Glasgow.JSONFormatter, %{metadata: [:request_id]}}` to
  add selected keys inside the `metadata` object. The default is no metadata.
  """

  @spec format(map(), map()) :: String.t()
  def format(event, options) do
    {module, opts} = Logger.Formatter.new(format: "$message", colors: [enabled: false])
    message = module.format(event, opts) |> IO.chardata_to_string()
    metadata = Map.take(event.meta, Map.get(options, :metadata, []))

    %{
      timestamp: DateTime.from_unix!(event.meta.time, :microsecond) |> DateTime.to_iso8601(),
      level: Atom.to_string(event.level),
      message: message,
      metadata: Map.new(metadata, fn {key, v} -> {Atom.to_string(key), value(v)} end)
    }
    |> JSON.encode!()
  end

  defp value(v) when is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp value(v) when is_binary(v), do: if(String.valid?(v), do: v, else: inspect(v))
  defp value(v), do: inspect(v)
end
