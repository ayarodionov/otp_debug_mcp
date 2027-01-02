defmodule OtpDebugMcp.ForecastTest do
  use ExUnit.Case, async: false

  alias OtpDebugMcp.{Forecast, Recorder, TestTarget}

  @limits %{atoms: 1_048_576, processes: 262_144, ports: 65_536}

  # `n` points ten seconds apart.
  defp points(n, fun), do: for(i <- 0..(n - 1), do: {1_000 + i * 10, fun.(i)})

  test "steady growth: when it reaches the limit, and what happens then" do
    # 1,000 atoms a second, 540,000 short of the limit at the end.
    atoms = points(31, &(1_048_576 - 540_000 - (30 - &1) * 10_000))

    assert [text] = Forecast.texts(%{atoms: atoms}, @limits)

    assert text =~
             "At the rate of the last 5 min (1,000 a second), the atom table is full in about 9 min"

    assert text =~ "508,576 of 1,048,576 now (49%)"
    assert text =~ "The VM then crashes"
  end

  test "the soonest comes first" do
    series = %{
      atoms: points(10, &(500_000 + &1 * 10_000)),
      processes: points(10, &(200_000 + &1 * 5_000))
    }

    assert [first, second] = Forecast.texts(series, @limits)
    assert first =~ "process limit"
    assert second =~ "atom table"
  end

  test "no forecast from growth that stopped, fell, jumped once or only wobbles" do
    for fun <- [
          # Warming up, then flat.
          &min(200_000 + &1 * 10_000, 240_000),
          &(240_000 - &1 * 1_000),
          fn i -> if i < 15, do: 100_000, else: 200_000 end,
          fn i -> 100_000 + rem(i * 7_919, 5_000) end,
          fn _ -> 100_000 end
        ] do
      assert Forecast.texts(%{processes: points(30, fun)}, @limits) == []
    end
  end

  test "no forecast from too short a look, or too far ahead of it" do
    assert Forecast.reach([{0, 0}, {10, 1_000}], 1_000) == nil
    assert Forecast.reach([{0, 0}], 1_000) == nil
    assert Forecast.reach([], 1_000) == nil
    assert %{seconds: 3_000.0} = Forecast.reach([{0, 0}, {30, 30}], 3_000)
    assert Forecast.reach([{0, 0}, {30, 30}], 3_001) == nil
    # Already there.
    assert Forecast.reach([{0, 0}, {30, 30}], 0) == nil
  end

  test "growth that speeds up is forecast at its latest rate" do
    f = Forecast.reach(points(20, &(&1 * &1 * 100)), 100_000)
    # Overall 190 a second; over the latter half, more.
    assert f.per_second > 250
  end

  test "memory: the room left is what the OS counts, against the container's limit" do
    limits = %{memory: 1_000_000_000, memory_used: 700_000_000}
    # erlang:memory says 400 MB, growing 1 MB a second.
    memory = points(31, &(100_000_000 + &1 * 10_000_000))

    assert [text] = Forecast.texts(%{memory: memory}, limits)

    assert text =~
             "(1.0 MB a second), the node reaches its container's memory limit in about 5 min"

    assert text =~ "700 MB of 1,000 MB now (70%)"
    assert Forecast.texts(%{memory: memory}, @limits) == []
  end

  test "history says it first, and not without limits" do
    samples =
      for i <- 0..29 do
        %{
          at: 1_000 + i * 10,
          memory: %{total: 100_000_000},
          counts: %{processes: 100, ports: 10, atoms: 500_000 + i * 10_000, run_queue: 0},
          top_memory: [],
          top_mailbox: [],
          top_reductions: [],
          ets: []
        }
      end

    report = %{
      samples: samples,
      started: 1_000,
      ends: 4_600,
      interval_ms: 10_000,
      keep: 360,
      taken: 30,
      failed: 0,
      spaced_out: 0,
      recording: true,
      read_at: 1_295,
      expires: 90_000
    }

    assert [forecast, rise | _] = Recorder.history(report, limits: @limits).conclusions
    assert forecast =~ "the atom table is full in about 4 min"
    assert rise =~ "The number of atoms rose"
    refute Enum.any?(Recorder.history(report).conclusions, &(&1 =~ "full in"))
  end

  describe "on a node" do
    setup do
      target = TestTarget.start()
      on_exit(fn -> TestTarget.stop(target) end)
      {:ok, _} = TestTarget.connect(target)
      :ok
    end

    test "its limits, and the container's memory limit where there is one" do
      dir = Path.join(System.tmp_dir!(), "forecast_#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(dir, "memory"))
      on_exit(fn -> File.rm_rf!(dir) end)

      none = Forecast.limits(cgroup_root: dir)
      assert none.atoms == 1_048_576
      assert none.processes > 1_000 and none.ports > 100
      refute Map.has_key?(none, :memory)

      File.write!(Path.join(dir, "memory/memory.limit_in_bytes"), "9223372036854771712\n")
      refute Map.has_key?(Forecast.limits(cgroup_root: dir), :memory)
      File.write!(Path.join(dir, "memory/memory.limit_in_bytes"), "268435456\n")
      assert %{memory: 268_435_456, memory_used: used} = Forecast.limits(cgroup_root: dir)
      assert used > 1_000_000

      File.write!(Path.join(dir, "memory.max"), "536870912\n")
      assert %{memory: 536_870_912} = Forecast.limits(cgroup_root: dir)
    end
  end
end
