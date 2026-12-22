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

  test "zero retries returns the first failure" do
    {url, task} = server([503])
    assert {:error, 503, _} = Glasgow.send(url, [{"app", "test"}], "hello", nil, max_retries: 0)
    Task.await(task)
  end
end
