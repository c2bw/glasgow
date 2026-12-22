defmodule Glasgow.BufferTest do
  use ExUnit.Case
  use Mimic
  setup :set_mimic_global

  setup do
    parent = self()

    Mimic.stub(Req, :post, fn request ->
      send(parent, {:push, entries(request)})
      {:ok, %Req.Response{status: 204}}
    end)

    ref = make_ref()
    :ok = :telemetry.attach_many(ref, [[:glasgow, :drop], [:glasgow, :push]], &__MODULE__.observe/4, parent)

    on_exit(fn ->
      Glasgow.Buffer.remove(:buffer_test)
      :telemetry.detach(ref)
    end)
  end

  def observe([:glasgow, name], measurements, %{handler: :buffer_test} = meta, pid), do: send(pid, {name, measurements, meta})
  def observe(_, _, _, _), do: :ok

  def format(%{msg: {:string, "bad"}}, _), do: raise("formatter error")
  def format(%{msg: {:string, line}}, %{prefix: prefix}), do: [prefix, line]

  defp entries(request) do
    {:ok, bytes} = Snappyrex.decompress(request.body, format: :raw)
    [stream] = Logproto.PushRequest.decode(bytes).streams
    stream.entries
  end

  defp handler(opts) do
    config = Map.merge(%{url: "http://localhost", labels: [{"app", "test"}], flush_interval: 60_000}, Map.new(opts))
    {:ok, h} = Glasgow.adding_handler(%{id: :buffer_test, config: config, formatter: {__MODULE__, %{prefix: "!"}}})
    h
  end

  defp log(h, line),
    do:
      Glasgow.log(
        %{level: :info, msg: {:string, line}, meta: %{time: System.system_time(:microsecond), user: 42, extra: "hidden"}},
        h
      )

  test "size flush, custom formatting and selected structured metadata" do
    h = handler(batch_size: 2, structured_metadata: [:user])
    log(h, "one")
    refute_received {:push, _}
    log(h, "two")
    assert_receive {:push, [%{line: "!one", structuredMetadata: [%{name: "user", value: "42"}]}, %{line: "!two"}]}, 1000
    assert_receive {:push, %{count: 2, duration: _}, %{status: 204}}
  end

  test "interval flush isolates formatter failures" do
    h = handler(flush_interval: 20)
    log(h, "bad")
    log(h, "ok")
    assert_receive {:drop, %{count: 1}, %{reason: :format}}, 1000
    assert_receive {:push, [%{line: "!ok"}]}, 1000
  end

  test "shutdown drains pending batches without combining different configurations" do
    log(handler(org_id: "one"), "one")
    log(handler(org_id: "two"), "two")
    assert :ok = Glasgow.removing_handler(%{id: :buffer_test})
    assert_received {:push, [%{line: "!one"}]}
    assert_received {:push, [%{line: "!two"}]}
  end

  for {policy, expected} <- [drop_newest: "!two", drop_oldest: "!three"] do
    test "limits concurrent workers and applies #{policy} while blocked" do
      parent = self()

      Mimic.stub(Req, :post, fn req ->
        send(parent, {:worker, self(), entries(req)})

        receive do
          :continue -> {:ok, %Req.Response{status: 204}}
        after
          3000 -> raise "blocked worker"
        end
      end)

      h = handler(batch_size: 1, max_buffer_size: 1, overflow: unquote(policy))
      log(h, "one")
      assert_receive {:worker, pid, [%{line: "!one"}]}, 1000
      log(h, "two")
      log(h, "three")
      assert_received {:drop, %{count: 1}, %{reason: unquote(policy)}}
      refute_received {:worker, _, _}
      send(pid, :continue)
      assert_receive {:worker, next, [%{line: unquote(expected)}]}, 1000
      send(next, :continue)
      assert :ok = Glasgow.flush(:buffer_test)
    end
  end

  test "flush waits for earlier workers even when the last batch finishes first" do
    parent = self()

    Mimic.stub(Req, :post, fn request ->
      [%{line: line}] = entries(request)
      send(parent, {:started, line, self()})

      receive do
        :finish -> {:ok, %Req.Response{status: 204}}
      after
        3000 -> raise "blocked worker"
      end
    end)

    h = handler(batch_size: 1, max_concurrency: 2)
    log(h, "one")
    log(h, "two")
    assert_receive {:started, "!one", first}, 1000
    assert_receive {:started, "!two", second}, 1000
    send(second, :finish)
    assert_receive {:push, %{count: 1}, %{status: 204}}, 1000
    flush = Task.async(fn -> Glasgow.flush(:buffer_test) end)
    assert Task.yield(flush, 50) == nil
    send(first, :finish)
    assert Task.await(flush) == :ok
  end

  test "failure callback receives the original entries and terminal response" do
    parent = self()
    Mimic.stub(Req, :post, fn _ -> {:ok, %Req.Response{status: 400, body: "invalid"}} end)
    log(handler(on_failure: fn entries, error -> send(parent, {:failed, entries, error}) end), "one")
    assert :ok = Glasgow.flush(:buffer_test)
    assert_received {:failed, [%{line: "!one"}], {:error, 400, "invalid"}}
    assert_received {:push, %{count: 1}, %{status: 400}}
  end

  test "invalid delivery options are rejected" do
    for {key, value} <- [
          overflow: :oops,
          batch_size: 0,
          max_concurrency: -1,
          max_buffer_size: nil,
          flush_interval: 0,
          max_retries: -1,
          auth: :bad,
          org_id: "bad\n",
          headers: [{"host", "x"}],
          structured_metadata: :all,
          http_options: [body: "bad"],
          on_failure: true
        ] do
      assert {:error, _} =
               Glasgow.Configuration.validate_and_set(%{key => value, url: "https://example.com", labels: [{"app", "test"}]})
    end
  end
end
