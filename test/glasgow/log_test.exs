defmodule Glasgow.LogTest do
  use ExUnit.Case
  use Mimic

  test "forwards each string, report and format-string event exactly once" do
    parent = self()

    Mimic.stub(Req, :post, fn request ->
      send(parent, {:push, request.body})
      {:ok, %Req.Response{status: 204}}
    end)

    handler = %{
      formatter: Logger.Formatter.new(format: "$level $message", colors: [enabled: false]),
      config: %{level: :info, url: "http://localhost:3100", labels: [{"app", "test"}], metadata: []}
    }

    time = 1_683_900_000_123_456
    report_cb = fn %{code: code} -> {~c"report ~B", [code]} end

    for {msg, extra} <- [
          {{:string, "plain"}, %{}},
          {{:report, %{code: 42}}, %{report_cb: report_cb}},
          {{~c"failure ~B", [17]}, %{}}
        ] do
      assert :ok = Glasgow.log(%{level: :error, msg: msg, meta: Map.put(extra, :time, time)}, handler)
    end

    for pid <- Task.Supervisor.children(Glasgow.TaskSupervisor) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1000
    end

    lines =
      for _ <- 1..3 do
        assert_received {:push, body}
        {:ok, bytes} = Snappyrex.decompress(body, format: :raw)
        [%{entries: [entry], labels: ~s({app="test"})}] = Logproto.PushRequest.decode(bytes).streams
        assert entry.timestamp == Glasgow.Timestamp.from(time)
        entry.line
      end

    assert Enum.sort(lines) == ["error failure 17", "error plain", "error report 42"]
    refute_received {:push, _}
  end
end
