defmodule Glasgow.PropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Glasgow.{Configuration, Timestamp}
  alias Glasgow.Loki.Request

  property "Unix microseconds round-trip with normalized protobuf nanoseconds" do
    check all(micros <- integer(-2_000_000_000_000_000..2_000_000_000_000_000)) do
      time = Timestamp.from(micros)
      assert time.nanos in 0..999_999_999
      assert time.seconds * 1_000_000 + div(time.nanos, 1000) == micros
    end
  end

  property "stream labels preserve arbitrary Unicode values and control characters" do
    check all(value <- string(:utf8)) do
      stream = Request.stream([], [{"app", value}])
      assert "{app=" <> rest = stream.labels
      assert JSON.decode!(binary_part(rest, 0, byte_size(rest) - 1)) == value
    end
  end

  property "invalid buffer sizes are rejected" do
    check all(size <- integer(-1_000_000..0)) do
      assert {:error, _} =
               Configuration.validate_and_set(%{url: "https://example.com", labels: [{"app", "test"}], max_buffer_size: size})
    end
  end
end
