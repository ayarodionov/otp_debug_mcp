defmodule OtpDebugMcp.RingLoggerTest do
  use ExUnit.Case, async: false

  import OtpDebugMcp.ToolCase

  alias OtpDebugMcp.{Checks, Errors, TestTarget, Tools}

  # A node that logs as a Nerves device does: to RingLogger's buffer in
  # memory, with no log file and no console.
  setup_all do
    target = TestTarget.start(ring_logger: true)
    on_exit(fn -> TestTarget.stop(target) end)
    _ = TestTarget.call(target, :logger, :remove_handler, [:default])
    %{target: target}
  end

  setup %{target: target} do
    :ok = TestTarget.call(target, RingLogger.Server, :clear, [])
    {:ok, _} = TestTarget.connect(target)
    :ok
  end

  defp log(target, level, message, metadata \\ []),
    do: :ok = TestTarget.call(target, Logger, :bare_log, [level, message, metadata])

  # Logger hands entries to its backends asynchronously.
  defp flushed(target, n) do
    Enum.reduce_while(1..50, nil, fn _, _ ->
      if length(TestTarget.call(target, RingLogger, :get, [0, 0])) >= n,
        do: {:halt, :ok},
        else: Process.sleep(20) && {:cont, nil}
    end) || flunk("RingLogger did not get #{n} entries")
  end

  defp recent_errors(params), do: call_tool_json(Tools.RecentErrors, params)

  test "recent_errors reads what was logged before anyone listened", %{target: target} do
    log(target, :info, "booted")

    for ms <- [120, 340, 980],
        do: log(target, :error, "sensor 7 timed out after #{ms} ms", mfa: {Sensors, :poll, 1})

    log(target, :warning, "wifi signal weak")
    log(target, :debug, "polling")
    flushed(target, 6)

    assert {:ok, r} = recent_errors(%{duration_ms: 100})
    ring = r["ring_logger"]
    assert ring["entries_in_buffer"] == 6
    assert ring["max_size"] == 1024
    # warning and above: the three errors and the warning.
    assert ring["matching_entries"] == 4
    assert ring["read"] == "all 4"

    assert [timeouts, wifi] = ring["groups"]
    assert timeouts["level"] == "error"
    assert timeouts["entries"] == 3
    assert timeouts["first"] == "sensor 7 timed out after 120 ms"
    assert timeouts["latest"] == "sensor 7 timed out after 980 ms"
    assert timeouts["where"] =~ "Sensors.poll/1"
    assert timeouts["first_at"] =~ ~r/^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3}$/
    assert timeouts["latest_at"] >= timeouts["first_at"]

    assert wifi["level"] == "warning"
    assert wifi["first"] == "wifi signal weak"
    refute Map.has_key?(wifi, "latest")

    assert r["log_files"] =~ "RingLogger"
  end

  test "a lower level reads more, and a crash is there with its reason", %{target: target} do
    log(target, :info, "booted")
    _ = TestTarget.call(target, :erlang, :spawn, [:erlang, :error, [:sensor_unplugged]])
    flushed(target, 2)

    assert {:ok, r} = recent_errors(%{duration_ms: 100, level: "info"})
    groups = r["ring_logger"]["groups"]
    assert Enum.any?(groups, &(&1["level"] == "info" and &1["first"] == "booted"))

    assert Enum.any?(
             groups,
             &(&1["level"] == "error" and &1["first"] =~ "sensor_unplugged")
           )
  end

  test "logs says where the errors are when there's no file", %{target: target} do
    log(target, :error, "boom")
    flushed(target, 1)

    assert %{status: :ok, findings: f} = Checks.run(:logs)
    assert %{entries_in_buffer: 1, max_size: 1024} = f.ring_logger
    refute Map.has_key?(f.ring_logger, :persist_path)
    assert f.note =~ "RingLogger holds 1 entries in memory (it keeps the last 1024)"
    assert f.note =~ "lost when the node restarts"

    path = "/data/ring.log"

    :ok =
      TestTarget.call(target, Application, :put_env, [:logger, RingLogger, [persist_path: path]])

    on_exit(fn -> TestTarget.call(target, Application, :delete_env, [:logger, RingLogger]) end)

    assert %{findings: %{ring_logger: %{persist_path: ^path}, note: note}} = Checks.run(:logs)
    assert note =~ "saved to /data/ring.log now and then"
  end

  test "only the newest entries cross the link, cut short", %{target: target} do
    long = String.duplicate("x", 5_000)
    for i <- 1..310, do: log(target, :error, "event #{i} #{long}")
    flushed(target, 310)

    assert {:ok, ring} = Errors.ring_logger(:warning)
    assert ring.matching_entries == 310
    assert ring.read == "the newest 300 of 310"
    assert [group] = ring.groups
    assert group.entries == 300
    assert group.first =~ "event 11 "
    assert byte_size(group.first) <= 1_600
  end

  test "a node without RingLogger has none" do
    plain = TestTarget.start()
    on_exit(fn -> TestTarget.stop(plain) end)
    {:ok, _} = TestTarget.connect(plain)

    assert Errors.ring_logger(:warning) == {:ok, :none}
    assert {:ok, r} = recent_errors(%{duration_ms: 100})
    refute Map.has_key?(r, "ring_logger")
  end
end
