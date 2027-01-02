defmodule OtpDebugMcp.PhoenixTest do
  use ExUnit.Case, async: false

  import OtpDebugMcp.ToolCase

  alias OtpDebugMcp.{TestTarget, Tools}
  alias OtpDebugMcp.Fixtures.PhxShop

  defp phoenix(params), do: call_tool_json(Tools.Phoenix, params)

  defp target do
    target = TestTarget.start(phoenix: true)
    on_exit(fn -> TestTarget.stop(target) end)
    _ = TestTarget.call(target, :logger, :remove_handler, [:default])
    port = TestTarget.call(target, PhxShop, :start, [])
    {target, port}
  end

  test "endpoints, sockets, and a route an earlier one shadows" do
    {target, port} = target()
    {:ok, _} = TestTarget.connect(target)

    assert {:ok, r} = phoenix(%{duration_ms: 500})
    assert [e] = r["endpoints"]
    assert e["endpoint"] == "OtpDebugMcp.Fixtures.PhxShop.Endpoint"
    assert e["http"] == "127.0.0.1:#{port}"
    assert e["server"] == true
    assert "/live -> Phoenix.LiveView.Socket" in e["sockets"]

    assert [%{"routes" => 3, "live_routes" => 1, "shadowed" => [s]}] = r["routers"]
    assert s["route"] =~ "GET /products/search"
    assert s["unreachable_because_of"] =~ "GET /products/:id"
    assert Enum.any?(r["findings"], &(&1 =~ "routes can't be reached"))
  end

  test "LiveViews whose assigns grow with every broadcast" do
    {target, port} = target()
    for _ <- 1..3, do: TestTarget.call(target, PhxShop, :client, [port])
    {:ok, _} = TestTarget.connect(target)
    # 10 KB items, 100 a second, through the window and a bit before.
    :ok = TestTarget.call(target, PhxShop, :feed, [300, 10_000, 100])
    Process.sleep(300)

    assert {:ok, r} = phoenix(%{duration_ms: 2_000})
    assert [v] = r["live_views"]
    assert v["view"] == "OtpDebugMcp.Fixtures.PhxShop.FeedLive"
    assert v["processes"] == 3
    assert %{"growing" => 3, "processes_compared" => 3} = v["memory_growth"]
    assert [%{"assign" => "items", "length" => n} | _] = v["biggest_assigns"]
    assert n > 100
    assert [%{"topic" => "feed", "subscribers" => 3}] = hd(r["pubsub"])["topics_with_most"]
    assert [%{"grew_in_window" => %{"length" => _}} | _] = v["biggest_assigns"]
    assert Enum.any?(r["findings"], &(&1 =~ "assign items grew through the window"))
  end

  test "a slow handle_event, from Phoenix's telemetry" do
    {target, port} = target()
    tab = TestTarget.call(target, PhxShop, :client, [port])
    {:ok, _} = TestTarget.connect(target)

    clicker =
      spawn(fn ->
        for _ <- 1..6 do
          TestTarget.call(target, :erlang, :send, [tab, {:click, "slow"}])
          Process.sleep(250)
        end
      end)

    on_exit(fn -> Process.exit(clicker, :kill) end)

    assert {:ok, r} = phoenix(%{duration_ms: 2_000})

    assert [
             %{
               "what" => "OtpDebugMcp.Fixtures.PhxShop.FeedLive slow (handle_event)",
               "p95_ms" => p95
             }
             | _
           ] =
             r["window"]["live_view_callbacks"]

    assert p95 >= 300
    assert Enum.any?(r["findings"], &(&1 =~ "start_async"))
  end

  test "channel processes, by channel" do
    {target, port} = target()
    for room <- ~w(a b), do: TestTarget.call(target, PhxShop, :room, [port, room])
    Process.sleep(200)
    {:ok, _} = TestTarget.connect(target)

    assert {:ok, r} = phoenix(%{duration_ms: 500})

    assert [
             %{
               "channel" => "OtpDebugMcp.Fixtures.PhxShop.RoomChannel",
               "processes" => 2,
               "topics" => 2
             }
           ] =
             r["channels"]

    assert r["sockets"]["OtpDebugMcp.Fixtures.PhxShop.UserSocket"] == 2
  end

  test "LiveView's debug annotations: off, then on, on a local endpoint" do
    {target, _} = target()
    {:ok, _} = TestTarget.connect(target)

    assert {:ok, r} = phoenix(%{duration_ms: 500})

    assert r["live_view_debug"] == %{
             "debug_attributes" => false,
             "debug_heex_annotations" => false
           }

    refute Enum.any?(r["findings"], &(&1 =~ "debug_attributes"))

    :ok =
      TestTarget.call(target, Application, :put_env, [:phoenix_live_view, :debug_attributes, true])

    assert {:ok, r} = phoenix(%{duration_ms: 500})
    assert r["live_view_debug"]["debug_attributes"] == true
    assert Enum.any?(r["findings"], &(&1 =~ "info: LiveView's debug_attributes is on"))
  end

  describe "debug_findings" do
    @on %{debug_attributes: true, debug_heex_annotations: true}
    @local [url: [host: "localhost"], http: [ip: {127, 0, 0, 1}, port: 4000]]

    defp debug(debug, conf),
      do: OtpDebugMcp.Phoenix.debug_findings(debug, [{ShopWeb.Endpoint, conf, []}])

    test "warns on an endpoint that looks like production" do
      for conf <- [
            Keyword.put(@local, :url, host: "shop.example.com"),
            Keyword.put(@local, :http, ip: {0, 0, 0, 0}, port: 4000),
            Keyword.put(@local, :https, port: 443)
          ] do
        assert [{:warning, text}] = debug(@on, conf)
        assert text =~ "debug_attributes and debug_heex_annotations are on"
        assert text =~ "process pids, source files"
      end

      assert [{:warning, text}] =
               debug(%{@on | debug_attributes: false}, url: [host: "shop.example.com"])

      assert text =~ "debug_heex_annotations is on"
      refute text =~ "pids"
    end

    test "doesn't in development, or when they're off" do
      dev = [url: [host: "shop.test"], http: [ip: {0, 0, 0, 0}, port: 4000]]
      assert [{:info, _}] = debug(@on, @local)
      assert [{:info, _}] = debug(@on, dev ++ [code_reloader: true])
      assert [{:info, _}] = debug(@on, dev ++ [debug_errors: true])
      assert [] = debug(%{debug_attributes: false, debug_heex_annotations: false}, dev)
      assert [] = debug(nil, dev)
    end
  end

  test "explains a node without Phoenix" do
    target = TestTarget.start()
    on_exit(fn -> TestTarget.stop(target) end)
    {:ok, _} = TestTarget.connect(target)
    assert {:error, text} = call_tool(Tools.Phoenix, %{})
    assert text =~ "no Phoenix endpoint is running"
  end
end
