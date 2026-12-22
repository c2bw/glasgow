defmodule Glasgow.RequestTest do
  use ExUnit.Case
  alias Glasgow.{Configuration, Timestamp}
  alias Glasgow.Loki.Request

  test "escapes label values and sorts by seconds then nanos" do
    values = [{2, 0}, {1, 900}, {1, 100}]
    entries = for {s, n} <- values, do: Request.entry("test", Timestamp.new(s, n))
    stream = Request.stream(entries, [{"env", "a\"b\\c\n"}])
    assert stream.labels == ~S({env="a\"b\\c\n"})
    assert Enum.map(stream.entries, &{&1.timestamp.seconds, &1.timestamp.nanos}) == Enum.sort(values)
  end

  test "all entry constructors produce protobuf timestamps" do
    assert %Google.Protobuf.Timestamp{} = Request.entry("now").timestamp
    dt = ~U[2025-01-01 01:02:03.456789Z]
    assert Request.entry("line", dt) == Request.entry("line", DateTime.to_naive(dt))
    assert Request.entry("line", dt).timestamp == Timestamp.from(dt)
  end

  test "normalizes negative fractional timestamps" do
    assert Timestamp.from(~U[1969-12-31 23:59:59.500000Z]) == Timestamp.new(-1, 500_000_000)
  end

  test "rejects malformed configuration without raising" do
    for url <- [nil, "", "test", "http://", "ftp://test", "https://host:99999"] do
      assert {:error, _} = Configuration.validate_and_set(%{url: url})
    end

    for labels <- [nil, [:oops], %{}, [{"1", "v"}], [{"a", "v"}, {"a", "b"}]] do
      assert {:error, _} = Configuration.validate_and_set(%{url: "http://host", labels: labels})
    end

    assert {:error, _} = Configuration.validate_and_set(nil)
  end
end
