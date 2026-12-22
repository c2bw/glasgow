defmodule Glasgow.HTTPTest do
  use ExUnit.Case

  defp server(statuses) do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)

    task =
      Task.async(fn ->
        for status <- statuses do
          {:ok, client} = :gen_tcp.accept(socket, 3000)
          data = read_request(client, "")
          :ok = :gen_tcp.send(client, "HTTP/1.1 #{status} Test\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
          :gen_tcp.close(client)
          data
        end
      end)

    {"http://127.0.0.1:#{port}", task}
  end

  defp read_request(client, data) do
    with [headers, body] <- :binary.split(data, "\r\n\r\n"),
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, headers),
         true <- byte_size(body) >= String.to_integer(length) do
      {headers, body}
    else
      _ ->
        {:ok, more} = :gen_tcp.recv(client, 0, 2000)
        read_request(client, data <> more)
    end
  end

  test "retries transient POST failures with the same body and credentials" do
    {url, task} = server([503, 204])

    opts = [
      auth: {:bearer, "token"},
      org_id: "tenant",
      headers: [{"X-Extra", "value"}],
      max_retries: 1,
      http_options: [receive_timeout: 2000]
    ]

    assert :ok = Glasgow.send(url, [{"app", "test"}], "hello", nil, opts)
    assert [{headers, body}, {second, body}] = Task.await(task)

    for h <- [headers, second] do
      assert h =~ ~r/authorization: Bearer token/i
      assert h =~ ~r/x-scope-orgid: tenant/i
      assert h =~ ~r/x-extra: value/i
    end
  end

  def observe([:glasgow, event], measures, %{handler: :http_test}, pid), do: send(pid, {event, measures})
  def observe(_, _, _, _), do: :ok

  test "reports one retry, compression and flush measurements" do
    {url, task} = server([503, 204])
    events = for key <- [:queue, :retry, :batch, :flush], do: [:glasgow, key]
    :ok = :telemetry.attach_many(:http_check, events, &__MODULE__.observe/4, self())

    on_exit(fn ->
      :telemetry.detach(:http_check)
      Glasgow.Buffer.remove(:http_test)
    end)

    config = %{url: url, labels: [{"app", "test"}], max_retries: 1}
    {:ok, h} = Glasgow.adding_handler(%{id: :http_test, config: config, formatter: Logger.Formatter.new()})
    Glasgow.log(%{level: :info, msg: {:string, "hello"}, meta: %{time: System.system_time(:microsecond)}}, h)
    Glasgow.flush(:http_test)
    assert length(Task.await(task)) == 2
    assert_received {:retry, %{attempt: 1, delay: ms}}
    assert ms in 1..100
    assert_received {:batch, %{bytes: raw, compressed_bytes: encoded, streams: 1}}
    assert raw > 0 and encoded > 0
    assert_received {:queue, %{queued: 1}}
    assert_received {:flush, %{duration: duration}}
    assert duration > 0
    assert %{delivered: 1, retries: 1} = Glasgow.stats(:http_test)
  end

  test "zero retries returns the first failure" do
    {url, task} = server([503])
    assert {:error, 503, _} = Glasgow.send(url, [{"app", "test"}], "hello", nil, max_retries: 0)
    Task.await(task)
  end

  test "a severed connection retries against the recovering endpoint" do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)

    task =
      Task.async(fn ->
        {:ok, client} = :gen_tcp.accept(socket, 3000)
        {_, body} = read_request(client, "")
        :ok = :gen_tcp.close(client)
        {:ok, retry} = :gen_tcp.accept(socket, 3000)
        {_, ^body} = read_request(retry, "")
        :ok = :gen_tcp.send(retry, "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
        :gen_tcp.close(retry)
      end)

    assert :ok = Glasgow.send("http://127.0.0.1:#{port}", [{"app", "test"}], "retry", nil, max_retries: 1)
    Task.await(task)
  end
end
