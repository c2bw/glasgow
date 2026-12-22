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

  property "size-aware packing matches protobuf encoding and never exceeds its budget" do
    check all(
            lines <- list_of(string(:ascii, max_length: 300), max_length: 30),
            limit <- integer(16..1024)
          ) do
      rows =
        for {line, index} <- Enum.with_index(lines) do
          {~s({app="#{rem(index, 3)}"}), Request.entry(line, Timestamp.from(index)), index}
        end

      {skipped, batches} = Glasgow.Loki.Batch.split(rows, limit)
      ids = Enum.map(skipped, &elem(&1, 1)) ++ Enum.flat_map(batches, & &1.paths)
      assert Enum.sort(ids) == Enum.map(rows, &elem(&1, 2))

      for batch <- batches do
        assert byte_size(batch.raw) <= limit
        decoded = Logproto.PushRequest.decode(batch.raw)
        assert Logproto.PushRequest.encode(decoded) == batch.raw
        assert Enum.flat_map(decoded.streams, & &1.entries) == batch.entries
      end
    end
  end

  property "admission, eviction and draining agree with a bounded FIFO model" do
    check all(
            operations <- list_of(one_of([constant(:pop), positive_integer()]), max_length: 100),
            capacity <- integer(1..10),
            policy <- member_of([:drop_oldest, :drop_newest])
          ) do
      q = Glasgow.Queue.new(:model)
      c = %Configuration{max_buffer_size: capacity, overflow: policy}

      Enum.reduce(operations, [], fn op, model ->
        expected = step(op, q, c, model)
        assert Glasgow.Queue.stats(q).queued == length(expected)
        expected
      end)

      :ets.delete(q.events)
      :ets.delete(q.counters)
    end
  end

  defp step(:pop, q, _, []) do
    assert Glasgow.Queue.first(q) == :"$end_of_table"
    []
  end

  defp step(:pop, q, _, [head | rest]) do
    {key, _} = Glasgow.Queue.first(q)
    assert {_, _, ^head} = Glasgow.Queue.take(q, key)
    rest
  end

  defp step(n, q, c, model) do
    Glasgow.Queue.put(q, c, nil, n)
    size = if c.overflow == :drop_oldest, do: -c.max_buffer_size, else: c.max_buffer_size
    Enum.take(model ++ [n], size)
  end
end
