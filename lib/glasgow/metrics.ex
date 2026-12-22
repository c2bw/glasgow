defmodule Glasgow.Metrics do
  @moduledoc false

  def render(id, metrics) do
    handler = id |> Atom.to_string() |> JSON.encode!()
    counters = [:delivered, :dropped, :failed, :sampled, :retries, :bytes, :compressed_bytes]
    gauges = [:in_flight, :queued, :capacity, :queued_bytes, :consecutive_failures, :compression_ratio]

    for key <- counters ++ gauges, value = Map.fetch!(metrics, key), is_number(value), into: "" do
      {suffix, type} = if key in counters, do: {"_total", "counter"}, else: {"", "gauge"}
      name = "glasgow_#{key}#{suffix}"
      "# TYPE #{name} #{type}\n#{name}{handler=#{handler}} #{value}\n"
    end
  end
end
