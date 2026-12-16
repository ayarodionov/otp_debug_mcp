defmodule OtpDebugMcp.HologramTest do
  use ExUnit.Case, async: false

  import OtpDebugMcp.ToolCase

  alias OtpDebugMcp.{TestTarget, Tools}
  alias OtpDebugMcp.Fixtures.HoloShop

  defp hologram(params), do: call_tool_json(Tools.Hologram, params)

  defp target do
    target = TestTarget.start(hologram: true)
    on_exit(fn -> TestTarget.stop(target) end)
    _ = TestTarget.call(target, :logger, :remove_handler, [:default])
    :ok = TestTarget.call(target, HoloShop, :start, [])
    target
  end

  test "a node without Hologram says so" do
    target = TestTarget.start()
    on_exit(fn -> TestTarget.stop(target) end)
    {:ok, _} = TestTarget.connect(target)

    assert {:error, text} = call_tool(Tools.Hologram, %{duration_ms: 500})
    assert text =~ "Hologram isn't loaded"
  end

  test "streams that keep up, sessions and channels: nothing wrong" do
    target = target()
    TestTarget.call(target, HoloShop, :open, [3, :feed])
    TestTarget.call(target, HoloShop, :open, [2, {:room, 7}, [user: "u1"]])
    # A user id as Hologram generates them, a 128-bit number in 22 base62
    # digits: any other
    # names no user, and the session is anonymous.
    TestTarget.call(target, HoloShop, :sessions, [3, "0Ab3dEf6hIj9lMn2pQr5tU"])
    TestTarget.call(target, HoloShop, :sessions, [1, nil])
    {:ok, _} = TestTarget.connect(target)
    :ok = TestTarget.call(target, HoloShop, :feed, [:feed, 50, 10, 50])

    assert {:ok, r} = hologram(%{duration_ms: 1_000})
    assert r["status"] == "ok", inspect(r["findings"])
    assert r["hologram"]["version"] == "0.13.2"

    assert %{"open" => 5, "signed_in" => 2, "anonymous" => 3, "heap_cap_words" => 1_000_000} =
             r["streams"]

    refute r["streams"]["behind"]

    assert [%{"channel" => ":feed", "streams" => 3}, %{"channel" => "{:room, 7}", "streams" => 2}] =
             r["channels"]

    assert %{"mailbox" => 0, "parked_commands" => 0, "attach_wait_ms" => wait} =
             r["subscription_registry"]

    assert wait > 3_000
    assert %{"open" => 4, "users" => 1, "anonymous" => 1} = r["sync_sessions"]

    assert %{"topic" => "hologram:channel:feed", "subscribers" => 3} in r["pubsub"][
             "topics_with_most"
           ]
  end

  test "streams whose clients don't read: behind, against the heap cap" do
    target = target()
    TestTarget.call(target, HoloShop, :open, [3, :feed])
    TestTarget.call(target, HoloShop, :open, [2, :feed, [reading: :blocked]])
    {:ok, _} = TestTarget.connect(target)
    # 1,000 items each, 100 a second, through the window.
    :ok = TestTarget.call(target, HoloShop, :feed, [:feed, 300, 1_000, 100])
    Process.sleep(500)

    assert {:ok, r} = hologram(%{duration_ms: 1_500})
    assert r["status"] == "critical"
    assert %{"open" => 5, "behind" => 2, "most_behind" => [worst | _]} = r["streams"]
    assert %{"heap_cap_words" => 1_000_000, "heap_cap_mb" => 8.0} = r["streams"]
    assert worst["mailbox"] > 100
    assert worst["mailbox_growth_per_s"] > 0
    assert worst["seconds_to_cap"] > 0
    assert worst["channels"] == [":feed"]
    assert worst["status"] == "waiting"

    assert [f | _] = r["findings"]
    assert f =~ "2 of 5 tabs' streams are behind"
    assert f =~ "of the 1000000-word (8.0 MB) cap"
    assert f =~ "reaches in about"
    assert f =~ "the channels most streams bind: :feed"
  end

  # The VM checks max_heap_size when the process garbage-collects, which
  # it does only when it runs: one blocked in a write, with no
  # send_timeout to end it, goes past the cap.
  test "a blocked stream goes past the cap, and isn't killed" do
    target = target()
    [blocked] = TestTarget.call(target, HoloShop, :open, [1, :feed, [reading: :blocked]])
    {:ok, _} = TestTarget.connect(target)
    :ok = TestTarget.call(target, HoloShop, :feed, [:feed, 1_000, 1_000, 200])
    Process.sleep(4_000)

    assert {:ok, r} = hologram(%{duration_ms: 1_000})
    assert TestTarget.call(target, :erlang, :is_process_alive, [blocked])
    assert %{"most_behind" => [worst]} = r["streams"]
    assert String.to_integer(String.trim_trailing(worst["heap_of_cap"], "%")) > 100
    refute worst["seconds_to_cap"]
    assert worst["in"] == "prim_inet:send/4"
    assert worst["send_timeout_ms"] == "infinity"
    assert [f | _] = r["findings"]
    assert f =~ "critical: 1 of 1 tabs' streams are behind"
    assert f =~ "past it"
    assert f =~ "this one is waiting"
    assert f =~ "its socket has no send_timeout"
  end

  # Bandit sets a send_timeout (Thousand Island's, 30 s): a write blocked
  # that long fails and closes the connection.
  test "a stream blocked writing to a socket with a send_timeout says what ends it" do
    target = target()
    TestTarget.call(target, HoloShop, :open, [1, :feed, [reading: {:blocked, 30_000}]])
    {:ok, _} = TestTarget.connect(target)
    :ok = TestTarget.call(target, HoloShop, :feed, [:feed, 300, 1_000, 100])
    Process.sleep(500)

    assert {:ok, r} = hologram(%{duration_ms: 1_000})
    assert %{"most_behind" => [worst]} = r["streams"]
    assert worst["in"] == "prim_inet:send/4"
    assert worst["send_timeout_ms"] == 30_000
    assert [f | _] = r["findings"]
    assert f =~ "its socket's send_timeout is 30 s: a write blocked that long fails"
  end

  test "a stream that writes, slowly, is killed at the cap, and shows as closed" do
    target = target()
    [slow] = TestTarget.call(target, HoloShop, :open, [1, :feed, [reading: {:slow, 20}]])
    TestTarget.call(target, HoloShop, :open, [2, :feed])
    {:ok, _} = TestTarget.connect(target)
    :ok = TestTarget.call(target, HoloShop, :feed, [:feed, 1_000, 1_000, 200])
    # Behind by the first sample: it handles 50 a second of the 200.
    Process.sleep(1_000)

    assert {:ok, r} = hologram(%{duration_ms: 4_000})
    refute TestTarget.call(target, :erlang, :is_process_alive, [slow])
    assert %{"open" => 2, "closed_in_window" => 1, "closed_while_behind" => 1} = r["streams"]

    assert Enum.any?(
             r["findings"],
             &(&1 =~ "1 tab's stream closed in the window, 1 of them behind")
           )
  end
end
