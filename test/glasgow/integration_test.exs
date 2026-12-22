defmodule Glasgow.IntegrationTest do
  use ExUnit.Case
  @moduletag :loki

  test "Loki stores all three event types with structured metadata" do
    url = System.fetch_env!("LOKI_URL")
    org = System.get_env("LOKI_ORG_ID", "glasgow")
    run = Base.encode16(:crypto.strong_rand_bytes(8))
    config = %{url: url, labels: [{"run", run}, {"app", "quoted\"value"}], org_id: org, structured_metadata: [:request_id]}

    filter = fn
      %{meta: %{request_id: "abc"}} = event, _ -> event
      _, _ -> :stop
    end

    :ok =
      :logger.add_handler(:live, Glasgow, %{
        filters: [only_test: {filter, []}],
        config: config,
        formatter: Logger.Formatter.new(format: "$message", colors: [enabled: false])
      })

    on_exit(fn -> :logger.remove_handler(:live) end)
    meta = %{request_id: "abc"}
    :logger.error("plain", meta)
    :logger.error(%{code: 42}, Map.put(meta, :report_cb, fn %{code: code} -> {~c"report ~B", [code]} end))
    :logger.error(~c"failure ~B", [17], meta)

    assert :ok = Glasgow.flush(:live)
    query = ~s({run="#{run}"} | request_id="abc")
    assert Enum.sort(lines(url, org, query)) == ["failure 17", "plain", "report 42"]
    if System.get_env("LOKI_ORG_ID"), do: assert(lines(url, org <> "-other", query) == [])
  end

  test "routes JSON streams to the mapped tenant" do
    url = System.fetch_env!("LOKI_URL")
    org = System.get_env("LOKI_ORG_ID", "glasgow")
    run = Base.encode16(:crypto.strong_rand_bytes(8))

    config = %{
      url: url,
      labels: [{"run", run}, {"severity", {:event, :level}}],
      tenant_route: {:team, %{orders: org, inventory: org <> "-other"}}
    }

    {:ok, h} = Glasgow.adding_handler(%{id: :routes, formatter: {Glasgow.JSONFormatter, %{}}, config: config})
    on_exit(fn -> Glasgow.removing_handler(h) end)

    for {team, level} <- [orders: :info, orders: :error, inventory: :warning] do
      Glasgow.log(
        %{level: level, msg: {:string, Atom.to_string(team)}, meta: %{time: System.system_time(:microsecond), team: team}},
        h
      )
    end

    Glasgow.flush(:routes)
    assert %{delivered: 3} = Glasgow.stats(:routes)
    query = ~s({run="#{run}"})
    levels = fn tenant -> lines(url, tenant, query) |> Enum.map(&JSON.decode!(&1)["level"]) |> Enum.sort() end

    if System.get_env("LOKI_ORG_ID") do
      assert levels.(org) == ["error", "info"]
      assert levels.(org <> "-other") == ["warning"]
    else
      assert levels.(org) == ["error", "info", "warning"]
    end
  end

  defp lines(url, org, query) do
    response = Req.get!(url <> "/loki/api/v1/query_range", headers: [{"X-Scope-OrgID", org}], params: [query: query])
    assert response.status == 200
    for stream <- response.body["data"]["result"], [_, line | _] <- stream["values"], do: line
  end
end
