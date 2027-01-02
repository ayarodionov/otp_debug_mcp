defmodule OtpDebugMcp.Forecast do
  @moduledoc """
  When something that grows reaches its limit, at the rate it grew: atoms,
  processes and ports against the VM's limits, and memory against the
  container's. Snapshot diffs and the flight recorder's history say it.

  A straight line from a short look says little about the far future, so
  a forecast is made only where the observation supports one:

    * with several samples, the growth must be steady (a line fits them) and
      still going on in the latter half, whose rate is the one used;
    * it reaches at most 100 times as far ahead as the window was long,
      and 1,000 times for atoms, which are never freed.
  """

  alias OtpDebugMcp.Checks

  @reach 100
  @atom_reach 1_000
  @min_window_s 20
  @min_fit 0.8

  # The container's memory limit, from the files vm_config reads too.
  @limits ~S"""
  Read = fun(F) -> case file:read_file(F) of {ok, B} -> string:trim(B); _ -> <<>> end end,
  Int = fun(B) -> case catch binary_to_integer(B) of N when is_integer(N) -> N; _ -> undefined end end,
  Memory = case Int(Read(Root ++ "/memory.max")) of
    undefined ->
      case Int(Read(Root ++ "/memory/memory.limit_in_bytes")) of
        L when is_integer(L), L < 1 bsl 60 -> L;
        _ -> undefined
      end;
    M -> M
  end,
  [{atoms, erlang:system_info(atom_limit)}, {processes, erlang:system_info(process_limit)},
   {ports, erlang:system_info(port_limit)}, {memory, Memory}].
  """

  @doc """
  The node's limits: `:atoms`, `:processes`, `:ports`, and in a container
  with one `:memory`, with `:memory_used`, what the OS charges the node now.
  """
  def limits(opts \\ []) do
    root = String.to_charlist(opts[:cgroup_root] || "/sys/fs/cgroup")

    case Checks.remote_eval(@limits, Root: root) do
      {:ok, limits} when is_list(limits) ->
        limits = for {k, v} <- limits, is_integer(v), into: %{}, do: {k, v}

        with %{memory: _} <- limits,
             {:ok, {:ok, used, _how}} <- Checks.os_memory() do
          Map.put(limits, :memory_used, used)
        else
          _ -> Map.delete(limits, :memory)
        end

      _ ->
        %{}
    end
  end

  @doc """
  Sentences for the series that reach a limit, soonest first. `series` is
  a map from `:atoms`, `:processes`, `:ports` and `:memory` to points,
  `{seconds, value}`, oldest first.
  """
  def texts(series, limits) do
    for {what, points} <- series,
        limit = limits[what],
        used = if(what == :memory, do: limits[:memory_used], else: last_value(points)),
        is_integer(limit) and is_number(used),
        %{seconds: seconds} = f <- [reach(points, limit - used, reach_of(what))] do
      {seconds, text(what, f, used, limit)}
    end
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
  end

  defp reach_of(:atoms), do: @atom_reach
  defp reach_of(_), do: @reach

  defp last_value([]), do: nil
  defp last_value(points), do: points |> List.last() |> elem(1)

  @doc """
  In how many seconds `points` grow by `room` more, as `%{seconds:,
  per_second:, window:}`, or nil if they don't support saying so. `reach`
  is how many times the window's length it may look ahead.
  """
  def reach(points, room, reach \\ @reach)
  def reach([], _, _), do: nil
  def reach([_], _, _), do: nil
  def reach(_, room, _) when room <= 0, do: nil

  def reach(points, room, reach) do
    window = elem(List.last(points), 0) - elem(hd(points), 0)
    {rate, steady?} = rate(points)

    if window >= @min_window_s and steady? and rate > 0 and room / rate <= reach * window,
      do: %{seconds: room / rate, per_second: rate, window: window}
  end

  # Two or three points are a difference, with no telling whether it's steady.
  defp rate(points) when length(points) < 4 do
    {t1, v1} = hd(points)
    {t2, v2} = List.last(points)
    {(v2 - v1) / max(t2 - t1, 1), true}
  end

  defp rate(points) do
    {overall, fit} = line(points)
    {recent, _} = points |> Enum.drop(div(length(points), 2) - 1) |> line()
    {recent, overall > 0 and fit >= @min_fit and recent >= overall / 2}
  end

  # The least-squares line through the points: its slope, and R².
  defp line(points) do
    n = length(points)
    mt = Enum.sum(Enum.map(points, &elem(&1, 0))) / n
    mv = Enum.sum(Enum.map(points, &elem(&1, 1))) / n

    {tt, tv, vv} =
      Enum.reduce(points, {0.0, 0.0, 0.0}, fn {t, v}, {tt, tv, vv} ->
        {tt + (t - mt) * (t - mt), tv + (t - mt) * (v - mv), vv + (v - mv) * (v - mv)}
      end)

    if tt == 0 or vv == 0, do: {0.0, 0.0}, else: {tv / tt, tv * tv / (tt * vv)}
  end

  defp text(what, f, used, limit) do
    "At the rate of #{if f.window < 120, do: "these #{round(f.window)} s", else: "the last #{span(f.window)}"} " <>
      "(#{per_second(what, f.per_second)}), #{subject(what)} in about #{span(f.seconds)}: " <>
      "#{amount(what, used)} of #{amount(what, limit)} now (#{round(100 * used / limit)}%). " <>
      consequence(what)
  end

  defp subject(:atoms), do: "the atom table is full"
  defp subject(:processes), do: "the node reaches its process limit"
  defp subject(:ports), do: "the node reaches its port limit"
  defp subject(:memory), do: "the node reaches its container's memory limit"

  defp consequence(:atoms),
    do: "The VM then crashes; atoms are never freed, so only stopping what creates them helps."

  defp consequence(:processes), do: "Spawning a process then fails (system_limit)."

  defp consequence(:ports),
    do: "Opening a socket, file or program then fails; the OS's open-file limit may come first."

  defp consequence(:memory),
    do: "The kernel then kills the VM, with no crash dump and nothing in its logs."

  defp per_second(:memory, rate) when rate >= 1_000_000,
    do: "#{Float.round(rate / 1_000_000, 1)} MB a second"

  defp per_second(:memory, rate), do: "#{round(rate / 1_000)} KB a second"
  defp per_second(_, rate) when rate >= 10, do: "#{count(round(rate))} a second"
  defp per_second(_, rate), do: "#{count(round(rate * 60))} a minute"

  defp amount(:memory, bytes), do: "#{count(round(bytes / 1_000_000))} MB"
  defp amount(_, n), do: count(n)

  @doc "A rough time: as precise as a forecast can be."
  def span(s) when s < 90, do: "#{round(s)} s"
  def span(s) when s < 5_400, do: "#{round(s / 60)} min"
  def span(s) when s < 172_800, do: "#{round(s / 3_600)} h"
  def span(s), do: "#{round(s / 86_400)} days"

  defp count(n),
    do: n |> Integer.to_string() |> String.replace(~r/(?<=\d)(?=(\d{3})+$)/, ",")
end
