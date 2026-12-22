defmodule Glasgow.ProductionTest do
  use ExUnit.Case
  alias Glasgow.{Configuration, Policy}
  @id :production_test
  @moduletag :tmp_dir

  setup do
    on_exit(fn ->
      :logger.remove_handler(@id)
      Glasgow.Buffer.remove(@id)
    end)
  end

  defp respond(status) do
    parent = self()

    fn request ->
      {:ok, bytes} = Snappyrex.decompress(request.body, format: :raw)
      send(parent, {:received, Logproto.PushRequest.decode(bytes).streams})
      {:ok, %Req.Response{status: status}}
    end
  end

  defp install(options) do
    config =
      Map.merge(
        %{url: "http://localhost", labels: [{"app", "test"}], transport: respond(204), on_failure: fn _, _ -> :ok end},
        Map.new(options)
      )

    :ok =
      :logger.add_handler(@id, Glasgow, %{config: config, formatter: {Glasgow.JSONFormatter, %{metadata: [:password, :profile]}}})
  end

  defp emit(msg, meta \\ %{}) do
    {:ok, h} = :logger.get_handler_config(@id)
    Glasgow.log(%{level: :info, msg: {:string, msg}, meta: Map.put(meta, :time, System.system_time(:microsecond))}, h)
  end

  test "redacts reports and nested data without changing caller metadata" do
    event = %{level: :info, msg: {:report, %{password: "abc"}}, meta: %{data: [{"PaSSword", "abc"}], value: {:ok, 1, 2}}}
    assert {:ok, clean} = Policy.apply_event(%Configuration{redact: [:password]}, event)
    assert clean.msg == {:report, %{password: "[REDACTED]"}}
    assert clean.meta.data == [{"PaSSword", "[REDACTED]"}]
    assert event.meta.data == [{"PaSSword", "abc"}]
    assert {:error, :policy} = Policy.apply_event(%Configuration{redactor: fn _ -> raise "invalid" end}, event)
  end

  test "runtime configuration affects only future entries, sampling and health" do
    assert Glasgow.health(@id) == %{status: :idle}
    assert Glasgow.prometheus(@id) == ""
    assert {:error, :unknown_handler} = Glasgow.configure(@id, %{})
    install([])
    assert {:error, :disabled} = Glasgow.replay(@id)
    emit("first")
    assert :ok = Glasgow.configure(@id, %{sampling: %{info: 0.0}})
    emit("second")
    assert {:error, _} = Glasgow.configure(@id, %{sampling: %{info: 1.5}})
    Glasgow.flush(@id)
    assert %{status: :healthy, sampled: 1, delivered: 1, compression_ratio: ratio} = Glasgow.health(@id)
    assert ratio > 0
    assert_received {:received, [%{entries: [%{line: json}]}]}
    assert JSON.decode!(json)["message"] == "first"
    assert Glasgow.prometheus(@id) =~ ~s(glasgow_delivered_total{handler="production_test"} 1)

    assert :ok =
             Glasgow.configure(@id, %{sampling: %{}, transport: respond(503), circuit_breaker: %{threshold: 1, cooldown: 1000}})

    emit("third")
    Glasgow.flush(@id)
    assert %{status: :degraded, circuit: :open, consecutive_failures: 1} = Glasgow.health(@id)
  end

  test "redaction and trace capture precede storage, dead letters can be replayed after restart", %{tmp_dir: dir} do
    install(
      spool_dir: dir,
      dead_letter: true,
      transport: respond(400),
      auth: {:bearer, "secret-token"},
      trace_context: fn _ -> %{trace_id: "trace-1", span_id: "span-2"} end,
      structured_metadata: [:trace_id, :span_id, :password],
      redact: [:password],
      redactor: fn event -> %{event | msg: {:string, "safe"}} end
    )

    emit("secret-line", %{password: "secret-value", profile: %{"password" => "secret-nested"}})
    [path] = Path.wildcard(Path.join(dir, "*/*.pending"))
    refute File.read!(path) =~ "secret"
    Glasgow.flush(@id)
    assert_received {:received, [%{entries: [entry]}]}
    assert JSON.decode!(entry.line)["message"] == "safe"
    assert Enum.sort(Enum.map(entry.structuredMetadata, & &1.value)) == ["[REDACTED]", "span-2", "trace-1"]
    assert [_] = Path.wildcard(Path.join(dir, "*/*.dead"))
    :ok = :logger.remove_handler(@id)
    install(spool_dir: dir, dead_letter: true)
    assert %{delivered: 1, invalid: 0} = Glasgow.replay(@id, :dead)
    assert_received {:received, [%{entries: [^entry]}]}
    assert %{delivered: 0} = Glasgow.replay(@id, :dead)
  end

  test "unacknowledged files survive restart and destination changes", %{tmp_dir: dir} do
    install(spool_dir: dir, org_id: "a", transport: respond(503))
    emit("retry")
    Glasgow.flush(@id)
    :ok = :logger.remove_handler(@id)
    install(spool_dir: dir, org_id: "b")
    assert %{delivered: 0} = Glasgow.replay(@id)
    :ok = Glasgow.configure(@id, %{org_id: "a"})
    [path] = Path.wildcard(Path.join(dir, "*/*.pending"))
    File.write!(path <> ".pending", "corrupt")
    assert %{delivered: 1, invalid: 1} = Glasgow.replay(@id)
    refute File.exists?(path)
  end

  test "replay flushes in-memory entries without a duplicate and reports write failures", %{tmp_dir: dir} do
    install(spool_dir: dir)
    emit("once")
    assert %{delivered: 0} = Glasgow.replay(@id)
    assert_received {:received, _}
    refute_received {:received, _}
    file = Path.join(dir, "file")
    File.write!(file, "data")
    :ok = Glasgow.configure(@id, %{spool_dir: file})
    emit("fail")
    assert %{dropped: 1} = Glasgow.stats(@id)
  end

  test "invalid opt-in policies fail registration" do
    for {key, v} <- [redactor: true, transport: false, redact: [1], spool_dir: "relative", sampling: %{bad: 1}, dead_letter: true] do
      assert {:error, _} = Configuration.validate_and_set(%{key => v, url: "https://example.com", labels: [{"app", "test"}]})
    end
  end
end
