defmodule Glasgow.HardeningTest do
  use ExUnit.Case
  use Mimic
  setup :set_mimic_global
  alias Glasgow.Configuration

  setup do
    parent = self()

    Mimic.stub(Req, :post, fn req ->
      {:ok, bytes} = Snappyrex.decompress(req.body, format: :raw)

      send(
        parent,
        {:post, Req.Request.get_header(req, "x-scope-orgid"), Logproto.PushRequest.decode(bytes).streams, byte_size(bytes)}
      )

      {:ok, %Req.Response{status: 204}}
    end)

    on_exit(fn -> Glasgow.Buffer.remove(:hardening) end)
  end

  defp handler(opts) do
    config = Map.merge(%{url: "http://localhost", labels: [{"app", "test"}], flush_interval: 60_000}, Map.new(opts))

    {:ok, h} =
      Glasgow.adding_handler(%{
        id: :hardening,
        config: config,
        formatter: Logger.Formatter.new(format: "$message", colors: [enabled: false])
      })

    h
  end

  defp log(h, msg, meta \\ %{}) do
    Glasgow.log(%{level: :info, msg: {:string, msg}, meta: Map.put(meta, :time, System.system_time(:microsecond))}, h)
  end

  test "rejects misspelled options, missing labels and invalid opt-ins" do
    config = %{url: "http://localhost", labels: [{"app", "test"}]}
    assert {:error, message} = Configuration.validate_and_set(Map.put(config, :max_retrise, 0))
    assert message =~ "max_retries"
    assert {:error, 400, _} = Glasgow.send(config.url, config.labels, "hi", nil, max_retrise: 0)

    for {key, v} <- [
          labels: [],
          shutdown_timeout: 0,
          max_buffer_bytes: 0,
          max_line_bytes: -1,
          max_batch_bytes: nil,
          oversized_line: :bad,
          tenant_route: {:team, %{}},
          circuit_breaker: %{threshold: 0, cooldown: 5}
        ] do
      assert {:error, _} = Configuration.validate_and_set(Map.put(config, key, v))
    end
  end

  test "a suspended dispatcher does not block producers or accumulate a mailbox per event" do
    h = handler(max_buffer_size: 10, overflow: :drop_newest)
    log(h, "first")
    [{pid, _}] = Registry.lookup(Glasgow.Registry, :hardening)
    :sys.suspend(pid)

    try do
      producer = Task.async(fn -> for i <- 1..100, do: log(h, to_string(i)) end)
      Task.await(producer, 500)
      assert {:message_queue_len, n} = Process.info(pid, :message_queue_len)
      assert n <= 1
      assert %{queued: 10, dropped: 91} = Glasgow.stats(:hardening)
    after
      :sys.resume(pid)
    end

    Glasgow.flush(:hardening)
    assert %{queued: 0, delivered: 10, dropped: 91} = Glasgow.stats(:hardening)
    assert_received {:post, _, [%{entries: entries}], _}
    assert length(entries) == 10
    refute_received {:post, _, _, _}
  end

  test "concurrent producers account for every event exactly once under overload" do
    h = handler(batch_size: 40, max_buffer_size: 20, max_concurrency: 3)

    1..2000
    |> Task.async_stream(fn i -> log(h, to_string(i)) end, max_concurrency: 100)
    |> Enum.each(fn result -> assert result == {:ok, :ok} end)

    Glasgow.flush(:hardening)
    assert %{delivered: sent, dropped: lost, queued: 0, in_flight: 0} = Glasgow.stats(:hardening)
    assert sent + lost == 2000
    assert sent <= 20
  end

  test "limits estimated buffer bytes, encoded protobuf bytes and UTF-8 lines" do
    h = handler(max_buffer_bytes: 6000, max_line_bytes: 4, max_batch_bytes: 50)
    log(h, String.duplicate("a", 7000))
    for _ <- 1..2, do: log(h, "abcé")
    assert %{queued_bytes: bytes, dropped: 1} = Glasgow.stats(:hardening)
    assert bytes > 0 and bytes <= 6000
    Glasgow.flush(:hardening)

    for _ <- 1..2 do
      assert_received {:post, _, [%{entries: [%{line: "abc"}]}], size}
      assert size <= 50
    end

    log(handler(max_line_bytes: 1, oversized_line: :drop), "long")
    log(handler(max_batch_bytes: 1), "long")
    Glasgow.flush(:hardening)
    assert %{dropped: 3, delivered: 2} = Glasgow.stats(:hardening)
  end

  test "groups dynamic streams, routes allowed tenants and drops missing keys" do
    h =
      handler(
        labels: [{"level", {:event, :level}}, {"region", {:metadata, :region}}],
        tenant_route: {:team, %{a: "org-a", b: "org-b"}}
      )

    log(h, "one", %{region: "us", team: :a})
    log(h, "two", %{region: "eu", team: :a})
    log(h, "three", %{region: "eu", team: :b})
    log(h, "missing", %{team: :a})
    log(h, "unmapped", %{team: :unknown})
    Glasgow.flush(:hardening)
    assert_received {:post, ["org-a"], [s1, s2], _}
    assert Enum.sort([s1.labels, s2.labels]) == [~s({region="eu",level="info"}), ~s({region="us",level="info"})]
    assert_received {:post, ["org-b"], [%{entries: [%{line: "three"}]}], _}
    assert %{dropped: 2, delivered: 3} = Glasgow.stats(:hardening)
  end

  test "allowlisted labels and oversized JSON reject invalid entries" do
    h = handler(labels: [{"region", {:metadata, :region, ["eu", "us"]}}], max_line_bytes: 200)
    assert {:error, _} = Glasgow.adding_handler(%{h | formatter: {Glasgow.JSONFormatter, %{metadata: :all}}})
    {:ok, h} = Glasgow.adding_handler(%{h | formatter: {Glasgow.JSONFormatter, %{}}})
    log(h, "one", %{region: "eu"})
    log(h, "two", %{region: "unknown"})
    log(h, String.duplicate("x", 250), %{region: "eu"})
    Glasgow.flush(:hardening)
    assert_received {:post, _, [%{entries: [%{line: json}]}], _}
    assert JSON.decode!(json)["message"] == "one"
    assert %{dropped: 2, delivered: 1} = Glasgow.stats(:hardening)
  end

  test "JSON metadata preserves strings and safely renders other terms" do
    event = %{level: :info, msg: {:string, "ready"}, meta: %{time: 0, name: "abc", tuple: {:ok, 5}}}

    assert %{"metadata" => %{"name" => "abc", "tuple" => "{:ok, 5}"}} =
             Glasgow.JSONFormatter.format(event, %{metadata: [:name, :tuple]}) |> JSON.decode!()
  end

  test "worker exit is counted once and does not strand a flush" do
    parent = self()

    Mimic.stub(Req, :post, fn _ ->
      send(parent, {:worker, self()})
      Process.sleep(:infinity)
    end)

    log(handler(batch_size: 1), "one")
    assert_receive {:worker, pid}, 1000
    Process.exit(pid, :kill)
    assert :ok = Glasgow.flush(:hardening)
    assert %{dropped: 1, delivered: 0} = Glasgow.stats(:hardening)
  end

  test "JSON formatter retains OTP formatting and selects metadata" do
    event = %{level: :error, msg: {~c"failure ~B", [17]}, meta: %{time: 0, user: 5, other: "private"}}
    line = Glasgow.JSONFormatter.format(event, %{metadata: [:user]})
    assert %{"level" => "error", "message" => "failure 17", "metadata" => %{"user" => 5}} = JSON.decode!(line)
  end

  test "transport failure opens circuit, then a successful probe restores service" do
    parent = self()
    Mimic.expect(Req, :post, fn _ -> {:error, %Req.TransportError{reason: :closed}} end)
    h = handler(circuit_breaker: %{threshold: 1, cooldown: 100}, on_failure: fn _, error -> send(parent, error) end)

    for _ <- 1..2 do
      log(h, "test")
      Glasgow.flush(:hardening)
    end

    assert_received {:error, 500, {:transport, :closed}}
    assert_received {:error, 503, {:circuit, :open}}
    Process.sleep(120)
    log(h, "probe")
    Glasgow.flush(:hardening)
    assert %{delivered: 1, failed: 2, last_success: %DateTime{}} = Glasgow.stats(:hardening)
  end

  test "only one recovery probe runs and a killed probe can be replaced" do
    q = Glasgow.Queue.new(:probe)
    config = handler(circuit_breaker: %{threshold: 1, cooldown: 5}).config
    parent = self()
    assert {:error, 500, _} = Glasgow.Circuit.run(q, config, fn -> {:error, 500, "offline"} end)
    Process.sleep(10)

    {pid, ref} =
      spawn_monitor(fn ->
        Glasgow.Circuit.run(q, config, fn ->
          send(parent, :probing)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :probing, 1000
    assert {:error, 503, {:circuit, :open}} = Glasgow.Circuit.run(q, config, fn -> :ok end)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert :ok = Glasgow.Circuit.run(q, config, fn -> :ok end)
  end

  test "shutdown cancels a blocked worker at the configured deadline" do
    parent = self()

    Mimic.stub(Req, :post, fn _ ->
      send(parent, {:pid, self()})
      Process.sleep(:infinity)
    end)

    log(handler(batch_size: 1, shutdown_timeout: 30), "one")
    assert_receive {:pid, pid}, 1000
    ref = Process.monitor(pid)
    assert :ok = Glasgow.Buffer.remove(:hardening)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 500
  end

  test "a stale success cannot close a newer open circuit" do
    q = Glasgow.Queue.new(:stale)
    c = handler(circuit_breaker: %{threshold: 1, cooldown: 60_000}).config
    parent = self()

    old =
      Task.async(fn ->
        Glasgow.Circuit.run(q, c, fn ->
          send(parent, :started)

          receive do
            :finish -> :ok
          end
        end)
      end)

    assert_receive :started
    assert {:error, 500, _} = Glasgow.Circuit.run(q, c, fn -> {:error, 500, "offline"} end)
    send(old.pid, :finish)
    assert :ok = Task.await(old)
    assert {:error, 503, {:circuit, :open}} = Glasgow.Circuit.run(q, c, fn -> flunk("stale success") end)
  end

  test "timed out and dead flush callers leave no waiters" do
    parent = self()

    Mimic.stub(Req, :post, fn _ ->
      send(parent, {:worker, self()})
      Process.sleep(:infinity)
    end)

    log(handler(batch_size: 1), "one")
    assert_receive {:worker, pid}, 1000
    [{buffer, _}] = Registry.lookup(Glasgow.Registry, :hardening)

    for _ <- 1..10 do
      assert catch_exit(Glasgow.flush(:hardening, 1))
    end

    assert :sys.get_state(buffer).waiters == %{}
    caller = spawn(fn -> Glasgow.flush(:hardening, :infinity) end)
    wait_for_count(buffer, 1, 100)
    Process.exit(caller, :kill)
    wait_for_count(buffer, 0, 100)
    Process.exit(pid, :kill)
    Glasgow.flush(:hardening)
  end

  defp wait_for_count(pid, count, remaining) do
    if map_size(:sys.get_state(pid).waiters) != count do
      assert remaining > 0
      Process.sleep(5)
      wait_for_count(pid, count, remaining - 1)
    end
  end

  test "partial formatting and worker death count each input once" do
    parent = self()

    Mimic.stub(Req, :post, fn _ ->
      send(parent, {:worker, self()})
      Process.sleep(:infinity)
    end)

    h = handler(batch_size: 2, labels: [{"region", {:metadata, :region}}])
    log(h, "missing region")
    log(h, "good", %{region: "eu"})
    assert_receive {:worker, pid}, 1000
    assert %{dropped: 1} = Glasgow.stats(:hardening)
    Process.exit(pid, :kill)
    Glasgow.flush(:hardening)
    assert %{dropped: 2, delivered: 0, failed: 0} = Glasgow.stats(:hardening)
  end

  test "shutdown counts only the unfinished part of a split batch" do
    Mimic.expect(Req, :post, fn _ -> {:ok, %Req.Response{status: 204}} end)
    Mimic.expect(Req, :post, fn _ -> Process.sleep(:infinity) end)
    :telemetry.attach(:shutdown_count, [:glasgow, :drop], &__MODULE__.observe/4, self())
    on_exit(fn -> :telemetry.detach(:shutdown_count) end)
    h = handler(max_batch_bytes: 50, shutdown_timeout: 100)
    log(h, "abc")
    log(h, "def")
    Glasgow.Buffer.remove(:hardening)
    assert_received {:shutdown_timeout, 1}
  end

  def observe(_, m, %{handler: :hardening, reason: reason}, pid), do: send(pid, {reason, m.count})
  def observe(_, _, _, _), do: :ok

  test "reconciles an abandoned reservation and a lost dispatcher wake-up" do
    h = handler(batch_size: 1, max_buffer_bytes: 10_000)
    log(h, "first")
    Glasgow.flush(:hardening)
    [{pid, q}] = Registry.lookup(Glasgow.Registry, :hardening)

    {writer, ref} =
      spawn_monitor(fn ->
        :ets.insert(q.counters, {{:writer, make_ref()}, self()})
        :ets.update_counter(q.counters, :size, [{2, 2}, {3, 200}, {4, 2}])
        event = %{level: :info, msg: {:string, "second"}, meta: %{time: System.system_time(:microsecond)}}
        :ets.insert(q.events, {Glasgow.Queue.marker(), 100, {h.config, h.formatter, event}})
        :ets.insert(q.counters, {:wake})
      end)

    assert_receive {:DOWN, ^ref, :process, ^writer, :normal}
    send(pid, :recover)
    assert_receive {:post, _, [%{entries: [%{line: "second"}]}], _}, 1000
    Glasgow.flush(:hardening)
    assert %{queued: 0, queued_bytes: 0, delivered: 2} = Glasgow.stats(:hardening)
  end
end
