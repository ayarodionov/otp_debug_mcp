defmodule OtpDebugMcp.Checks do
  @moduledoc """
  The diagnostic battery: encoded BEAM operational knowledge, in the spirit of
  recon + "Erlang in Anger".

  Each check returns a `%{check, status, findings, evidence}` map where
  `status` is `:ok | :warning | :critical | :error`. `run_all/0` runs every
  check and returns findings ranked worst-first — designed so an AI agent's
  *first* tool call already points at the likely problem instead of requiring
  twenty rounds of raw `process_info` calls.
  """

  alias OtpDebugMcp.{Format, Target}

  @checks [
    :vm_config,
    :message_queues,
    :call_chains,
    :supervisor_restarts,
    :binary_leak,
    :memory_breakdown,
    :allocator_fragmentation,
    :process_count,
    :atom_table,
    :ets_tables,
    :ports,
    :native_memory,
    :native_code,
    :stale_code,
    :logs,
    :distribution,
    :schedulers,
    :long_schedules,
    :socket_traffic,
    :top_reductions,
    :scheduler_time
  ]

  def all_checks, do: @checks

  # Checks diagnose leaves out, run only when asked for with run_check.
  @on_request []

  @doc "The checks that run only on request, not in `run_all/0`."
  def on_request, do: @on_request

  # run_all runs the checks in parallel, in two phases. The second measures
  # load (scheduler usage, the busiest processes) and atom growth, so it
  # runs once the first phase's scans of the node are over: otherwise this
  # tool's own work would show up as load, its rpc processes as the busiest.
  # (The atom check also keeps clear of this tool's first calls by itself.)
  @phases [
    [
      :vm_config,
      :message_queues,
      :call_chains,
      :supervisor_restarts,
      :binary_leak,
      :memory_breakdown,
      :allocator_fragmentation,
      :process_count,
      :ets_tables,
      :ports,
      :native_memory,
      :native_code,
      :stale_code,
      :logs
    ],
    [
      :schedulers,
      :scheduler_time,
      :long_schedules,
      :socket_traffic,
      :distribution,
      :top_reductions,
      :atom_table
    ]
  ]

  # A check that takes longer than this is reported as failed.
  @check_timeout 60_000

  # The first phase's scans run this many at a time, so that diagnose
  # doesn't add a burst of work to a node that is struggling already. The
  # second phase's are mostly windows of watching, which run together so
  # that they watch the same seconds.
  @max_scans 4

  # What quick leaves out: the checks that do more than read the node
  # (a garbage collection in every process, microstate accounting, a trace
  # session), and message_queues traces no senders.
  @not_quick [:binary_leak, :scheduler_time, :long_schedules]

  @doc "The checks `run_all(quick: true)` leaves out."
  def not_quick, do: @not_quick

  @doc """
  Run every check; findings ranked worst-first. With `quick: true`, only
  those that read the node, nothing that collects garbage or traces.
  """
  def run_all(opts \\ []) do
    # The tasks below are new processes: carry over the node Target.on/2
    # may have set for this one.
    node = Target.connected_node()
    quick? = Keyword.get(opts, :quick, false)
    leave_out = if quick?, do: @not_quick, else: []

    @phases
    |> Enum.with_index()
    |> Enum.flat_map(fn {checks, phase} ->
      run_parallel(checks -- leave_out, node, if(phase == 0, do: @max_scans), quick?)
    end)
    |> Enum.sort_by(fn %{status: s, check: c} ->
      {status_rank(s), Enum.find_index(@checks, &(&1 == c))}
    end)
  end

  defp run_parallel(checks, node, max, quick?) do
    checks
    |> Task.async_stream(
      fn check -> Target.on(node, fn -> run_one(check, quick?) end) end,
      timeout: @check_timeout,
      on_timeout: :kill_task,
      max_concurrency: max || length(checks)
    )
    |> Enum.zip(checks)
    |> Enum.map(fn
      {{:ok, result}, _check} -> result
      {{:exit, reason}, check} -> error_result(check, {:did_not_finish, reason})
    end)
  end

  # One check as run_all runs it: quick, message_queues traces no senders.
  defp run_one(:message_queues, quick?), do: message_queues(senders: not quick?)
  defp run_one(check, _quick?), do: run(check)

  defp message_queues(opts) do
    case OtpDebugMcp.Mailboxes.run(opts) do
      {:ok, status, findings, interpretation} ->
        result(:message_queues, status, findings, interpretation)

      err ->
        error_result(:message_queues, err)
    end
  end

  defp status_rank(:critical), do: 0
  defp status_rank(:error), do: 1
  defp status_rank(:warning), do: 2
  defp status_rank(:ok), do: 3

  # -- Individual checks ---------------------------------------------------------

  # The VM's setup against what it runs on: schedulers against the CPU
  # quota, memory against the container's limit, limits in use.
  def run(:vm_config) do
    case OtpDebugMcp.VmConfig.run() do
      {:ok, status, findings, interpretation} ->
        result(:vm_config, status, findings, interpretation)

      err ->
        error_result(:vm_config, err)
    end
  end

  # Who waits on whom: deadlocks, chains of calls, bottlenecks.
  def run(:call_chains) do
    case OtpDebugMcp.CallChains.run() do
      {:ok, status, findings, interpretation} ->
        result(:call_chains, status, findings, interpretation)

      err ->
        error_result(:call_chains, err)
    end
  end

  # Processes with large mailboxes. The single most common BEAM production
  # problem: a bottleneck process that can't keep up, usually visible long
  # before the node dies of memory exhaustion.
  def run(:message_queues),
    do: message_queues(senders: not OtpDebugMcp.Approval.read_only?())

  # Every supervisor's restart history, read from its own state. Erlang
  # supervisors (and Elixir's Supervisor) keep it in a #state{} record
  # whose intensity, period and restarts fields have sat at positions 6-8
  # for many OTP releases; DynamicSupervisor keeps it in its struct. Both
  # record monotonic seconds, newest first, and both mark themselves with
  # an '$initial_call' of {supervisor, Module, 1}, so one process scan
  # finds them all, including supervisors outside any application.
  #
  # InitialCall and History are shared with process_info's supervisor
  # context, through supervisor_funs/0.
  @supervisor_funs ~S"""
  InitialCall = fun(P) ->
    try erlang:process_info(P, {dictionary, '$initial_call'}) of
      {_, V} -> V;
      _ -> undefined
    catch error:badarg ->
      %% {dictionary, Key} is OTP 26.2+.
      case erlang:process_info(P, dictionary) of
        {dictionary, D} -> proplists:get_value('$initial_call', D);
        _ -> undefined
      end
    end
  end,
  History = fun
    (St) when is_tuple(St), tuple_size(St) >= 8, element(1, St) =:= state,
              is_integer(element(6, St)), is_integer(element(7, St)), is_list(element(8, St)) ->
      {static, element(3, St), element(6, St), element(7, St), element(8, St)};
    (#{restarts := R, max_restarts := I, max_seconds := Pe, strategy := S}) ->
      {dynamic, S, I, Pe, R};
    (_) ->
      unknown
  end,
  """

  @supervisor_scan ~S"""
  Now = erlang:monotonic_time(second),
  Name = fun(P) ->
    case erlang:process_info(P, registered_name) of
      {registered_name, N} when is_atom(N) -> N;
      _ -> P
    end
  end,
  {Now,
   [{P, M, Name(P), application:get_application(P),
     case catch sys:get_state(P, 1000) of
       {'EXIT', _} -> unresponsive;
       St -> History(St)
     end}
    || P <- erlang:processes(), {supervisor, M, _} <- [InitialCall(P)]]}.
  """

  # One supervisor's restart history, given as Sup.
  @restart_history ~S"""
  Name =
    case erlang:process_info(Sup, registered_name) of
      {registered_name, N} when is_atom(N) -> N;
      _ -> undefined
    end,
  case catch sys:get_state(Sup, 1000) of
    {'EXIT', _} -> {Name, unresponsive};
    St -> {Name, {erlang:monotonic_time(second), History(St)}}
  end.
  """

  # Restarts this recent count as happening now.
  @recent_s 60
  @sample_ms 2_000
  @max_sampled 10

  def run(:supervisor_restarts) do
    with {:ok, {now, sups}} <- remote_eval(@supervisor_funs <> @supervisor_scan) do
      restarted =
        for {pid, mod, name, app, {kind, strategy, intensity, period, [_ | _] = restarts}} <- sups do
          %{
            supervisor: Format.inspect(name),
            pid: Format.inspect(pid),
            application: app_name(app),
            kind: kind,
            strategy: strategy,
            raw_pid: pid
          }
          |> Map.merge(restart_summary(now, intensity, period, restarts))
          # Every Supervisor.start_link(children, opts) has this callback
          # module, so it says nothing.
          |> Map.merge(
            if mod == Supervisor.Default, do: %{}, else: %{module: Format.inspect(mod)}
          )
        end
        |> Enum.sort_by(& &1.last_restart_seconds_ago)

      unresponsive = for {_pid, _, name, _, :unresponsive} <- sups, do: Format.inspect(name)

      recent = Enum.filter(restarted, &(&1.last_restart_seconds_ago <= @recent_s))
      sampled = sample_restarting_children(recent)

      findings =
        Enum.map(restarted, fn s ->
          s |> Map.delete(:raw_pid) |> Map.merge(Map.get(sampled, s.raw_pid, %{}))
        end)

      status =
        cond do
          Enum.any?(restarted, & &1.at_limit) -> :critical
          recent != [] or unresponsive != [] -> :warning
          true -> :ok
        end

      result(
        :supervisor_restarts,
        status,
        %{
          supervisors_scanned: length(sups),
          restarted: findings,
          unresponsive: unresponsive
        },
        """
        Supervisors that have restarted children, from each supervisor's own
        restart history (only recent restarts are kept, so this shows current
        activity, not totals), most recent first. restarts_in_window counts
        restarts within the last max_seconds; at_limit means one more crash in
        that window makes the supervisor give up: it terminates all its children
        and exits, so its parent restarts it or, at the top, the application
        stops. A loop that stays below the limit is the worse case: nothing
        ever fails over, and it shows up only as intermittent errors from
        whatever depends on the child. A last restart within #{@recent_s}s
        means a crash loop may be running now: restarting_children names the
        children whose pid changed during a #{div(@sample_ms, 1000)}s sample,
        with the exit_reason (including the stack trace, with file and line)
        of each one seen to die. Next step: read the code at the top of that
        stack; trace_calls on the crashing function shows its arguments;
        recent_errors collects the crash reports, for children that crash
        less often than the sample catches.
        Unresponsive supervisors didn't answer within 1s, usually because
        they are blocked starting a child whose init hangs.
        """
      )
    else
      err -> error_result(:supervisor_restarts, err)
    end
  end

  # Refc-binary leaks, the classic hidden BEAM memory leak, come in two
  # kinds. Garbage references: a long-lived process that rarely runs holds
  # dead references GC would free; `recon:bin_leak/1` GCs every process and
  # reports who released the most. Live references: a process keeps a
  # slice of each large binary (a sub-binary), which pins the whole binary;
  # GC frees nothing, so the largest holders of binary memory are listed.
  @binary_holder_mb 50

  # Whether Pid can be asked sys:get_state: it's waiting in the loop of an
  # OTP behaviour, or of a Gleam actor, which answer system messages. Any
  # other process may not understand one, and some crash on it (recon's
  # trace processes do, ending the trace).
  @sys_safe ~S"""
  SysSafe = fun(P) ->
    Loops = [gen_server, gen_statem, gen_event, 'gleam@otp@actor'],
    case erlang:process_info(P, [current_function, dictionary]) of
      [{current_function, {erlang, hibernate, 3}}, {dictionary, D}] ->
        lists:keymember('$initial_call', 1, D);
      [{current_function, {M, _, _}}, _] ->
        lists:member(M, Loops);
      _ ->
        false
    end
  end,
  """

  # The binaries in a process's state, up to 2000: their own size against
  # the size of the binaries they point into. Slices (sub-binaries) pin far
  # more than they keep; whole binaries pin what they keep. Only for a
  # process that can answer sys:get_state.
  @held_binaries ~S"""
  Walk = fun W(_, {N, _, _} = Acc) when N >= 2000 -> Acc;
             W(B, {N, Kept, Pinned}) when is_binary(B) ->
               {N + 1, Kept + byte_size(B), Pinned + binary:referenced_byte_size(B)};
             W([H | T], Acc) -> W(T, W(H, Acc));
             W(T, Acc) when is_tuple(T) -> W(tuple_to_list(T), Acc);
             W(M, Acc) when is_map(M) -> W(maps:values(M), Acc);
             W(_, Acc) -> Acc
         end,
  case SysSafe(Pid) andalso (catch sys:get_state(Pid, 1000)) of
    false -> unavailable;
    {'EXIT', _} -> unavailable;
    State -> Walk(State, {0, 0, 0})
  end.
  """
  def run(:binary_leak) do
    with {:ok, leaks} <- Target.rpc(:recon, :bin_leak, [5], 15_000),
         {:ok, holders} <- Target.rpc(:recon, :proc_count, [:binary_memory, 5]),
         {:ok, total} <- Target.rpc(:erlang, :memory, [:binary]) do
      released =
        for {pid, freed, info} <- leaks, freed < -1_000 do
          %{pid: Format.inspect(pid), binaries_freed: -freed, info: format_proc_info(pid, info)}
        end

      largest =
        for {pid, bytes, info} <- holders, bytes > 0 do
          %{
            pid: Format.inspect(pid),
            binary_bytes: bytes,
            share_of_binary_memory: if(total > 0, do: Float.round(bytes / total, 2), else: 0.0),
            info: format_proc_info(pid, info)
          }
        end
        |> List.update_at(0, &Map.merge(&1, held_binaries(holders)))

      hoarder? =
        Enum.any?(largest, fn h ->
          h.binary_bytes >= @binary_holder_mb * 1_048_576 and h.share_of_binary_memory >= 0.5
        end)

      status =
        if hoarder? or Enum.any?(released, &(&1.binaries_freed > 100_000)),
          do: :warning,
          else: :ok

      findings = %{
        binary_memory_bytes: total,
        released_by_gc: released,
        largest_holders: largest
      }

      result(:binary_leak, status, findings, """
      Two kinds of refc binary leak. released_by_gc lists processes that let
      go of many binaries when force-GC'd (which this check does to every
      process): long-lived processes touching large binaries but rarely
      collecting; hibernating them or GCing after big work fixes it.
      largest_holders lists the processes referencing the most binary
      memory now; one holding most of it, and more over time in snapshot
      diffs, is the leak. For the largest, held_binaries samples the
      binaries in its state and tells two causes apart: slices
      (sub-binaries) of larger binaries, each pinning the whole binary it
      points into, fixed by binary:copy/1 on the slice before keeping it
      (the runtime copies slices of 64 bytes or less itself); or whole
      binaries accumulating, fixed by bounding what's kept. A cache holding
      binaries on purpose looks the same; check what the process is with
      process_info.
      """)
    else
      err -> error_result(:binary_leak, err)
    end
  end

  # Where the node's memory actually is (processes vs binary vs ets vs code).
  def run(:memory_breakdown) do
    with {:ok, mem} <- Target.rpc(:erlang, :memory, []) do
      total = mem[:total]

      # erlang:memory/0 categories overlap (atom, binary, code and ets are
      # all part of system; *_used are subsets), so report a partition.
      parts = [
        processes: mem[:processes],
        binary: mem[:binary],
        ets: mem[:ets],
        code: mem[:code],
        atom: mem[:atom],
        other_system: mem[:system] - mem[:binary] - mem[:ets] - mem[:code] - mem[:atom]
      ]

      breakdown =
        for {k, v} <- parts do
          %{category: k, bytes: v, percent: Float.round(100.0 * v / total, 1)}
        end
        |> Enum.sort_by(& &1.bytes, :desc)

      findings = %{total_bytes: total, breakdown: breakdown}

      result(:memory_breakdown, :ok, findings, """
      erlang:memory/0 as a partition summing to total (informational). High
      `processes` share: find the process holding it (message_queues check,
      process_info memory field). High `binary` share with
      modest `processes` share points to refc binaries (see binary_leak
      check); high `ets` means a table is growing (see ets_tables check).
      `other_system` is the runtime's own memory: its process and port
      tables, distribution and driver buffers, literals and persistent
      terms. It's often the largest category on a small or idle node, and
      rarely where a leak is; watch it in snapshot diffs before suspecting
      it.
      """)
    else
      err -> error_result(:memory_breakdown, err)
    end
  end

  # Memory the VM's allocators hold from the OS against what live data
  # uses. recon_alloc reads it from erlang:system_info({allocator, A}); its
  # set_unit/1 only affects snapshots, so these are always bytes.
  def run(:allocator_fragmentation) do
    with {:ok, allocated} <- Target.rpc(:recon_alloc, :memory, [:allocated]),
         {:ok, used} <- Target.rpc(:recon_alloc, :memory, [:used]),
         {:ok, peak} <- Target.rpc(:recon_alloc, :memory, [:allocated, :max]),
         {:ok, instances} <- Target.rpc(:recon_alloc, :fragmentation, [:current]) do
      unused = allocated - used
      usage = if allocated > 0, do: used / allocated, else: 1.0

      findings = %{
        allocated_bytes: allocated,
        used_bytes: used,
        unused_bytes: unused,
        usage: Float.round(usage, 3),
        peak_allocated_bytes: peak,
        allocators: allocator_slack(instances)
      }

      result(:allocator_fragmentation, fragmentation_status(unused, usage), findings, """
      Memory the VM's allocators hold from the OS (allocated_bytes, roughly
      what the OS sees as the node's memory, apart from what NIFs and drivers
      allocate themselves) against what live data uses (used_bytes, about
      erlang:memory(total)). The difference sits in partly empty carriers:
      fragmentation. Some is normal, since allocators keep carriers for reuse,
      and small nodes often show usage near 0.5 with tens of MB unused; it
      matters when unused_bytes is large. allocators names the allocators
      holding the most slack: binary_alloc after bursts of large binaries,
      eheap_alloc after process heap spikes, ets_alloc after table churn.
      ll_alloc holds long-lived data (code, atoms, tables made at boot) and
      keeps its carriers by design, so its slack isn't fragmentation to act
      on.
      peak_allocated_bytes far above allocated_bytes means memory went back
      to the OS after a spike. Remedies are allocator flags, such as a
      different allocation strategy (+MBas aobf for binary_alloc) or smaller
      carriers; see recon_alloc's documentation and the memory chapter of
      Erlang in Anger. If the OS reports much more than allocated_bytes, the
      rest is outside the allocators: NIFs, drivers, or the code area.
      """)
    else
      err -> error_result(:allocator_fragmentation, err)
    end
  end

  # Process count vs the node's process limit, and how fast it's moving:
  # two counts a second apart (each read's own rpc process is in both, so
  # it cancels out). Plus where the processes are: grouped by initial call
  # and current function, the largest groups with a sample's stack, since a
  # leak is one group that keeps growing, and its stack names the code.
  @process_sample_ms 1_000
  @process_groups ~S"""
  %% proc_lib's '$initial_call' names the real entry point; {dictionary,
  %% Key} is OTP 26.2+.
  InitialCall = fun(P) ->
    PI =
      try erlang:process_info(P, {dictionary, '$initial_call'}) of
        {_, V} -> V;
        _ -> undefined
      catch error:badarg ->
        case erlang:process_info(P, dictionary) of
          {dictionary, D} -> proplists:get_value('$initial_call', D);
          _ -> undefined
        end
      end,
    case PI of
      undefined ->
        case erlang:process_info(P, initial_call) of
          {initial_call, IC} -> IC;
          _ -> undefined
        end;
      _ ->
        PI
    end
  end,
  Groups = lists:foldl(
    fun(P, Acc) ->
      case erlang:process_info(P, current_function) of
        {current_function, CF} ->
          Key = {InitialCall(P), CF},
          {N, Sample} = maps:get(Key, Acc, {0, P}),
          Acc#{Key => {N + 1, Sample}};
        _ -> Acc
      end
    end, #{}, erlang:processes()),
  Top = lists:sublist(lists:reverse(lists:keysort(2,
          [{K, N, S} || {K, {N, S}} <- maps:to_list(Groups)])), 5),
  [{IC, CF, N, S,
    case erlang:process_info(S, current_stacktrace) of
      {current_stacktrace, Stack} -> lists:sublist(Stack, 4);
      _ -> []
    end} || {{IC, CF}, N, S} <- Top].
  """

  def run(:process_count) do
    started = System.monotonic_time(:microsecond)

    with {:ok, count0} <- Target.rpc(:erlang, :system_info, [:process_count]),
         {:ok, limit} <- Target.rpc(:erlang, :system_info, [:process_limit]),
         :ok <- Process.sleep(@process_sample_ms),
         {:ok, count} <- Target.rpc(:erlang, :system_info, [:process_count]),
         {:ok, groups} <- remote_eval(@process_groups) do
      seconds = (System.monotonic_time(:microsecond) - started) / 1_000_000
      rate = (count - count0) / seconds
      seconds_left = if rate > 0, do: round((limit - count) / rate)

      status =
        cond do
          count / limit > 0.9 -> :critical
          seconds_left && seconds_left < 3_600 -> :critical
          count / limit > 0.5 -> :warning
          rate >= 50 -> :warning
          true -> :ok
        end

      findings =
        %{
          count: count,
          limit: limit,
          growth_per_second: Float.round(rate * 1.0, 1),
          largest_groups:
            for {initial_call, current_function, n, sample, stack} <- groups do
              %{
                processes: n,
                initial_call: Format.inspect(initial_call),
                current_function: Format.inspect(current_function),
                sample: Format.inspect(sample),
                sample_stack: Format.inspect(stack)
              }
            end
        }
        |> Map.merge(if seconds_left, do: %{seconds_until_limit: seconds_left}, else: %{})

      result(:process_count, status, findings, """
      Near the limit the node dies with `system_limit`. growth_per_second is
      the net change over 1s: a steady climb (confirm with snapshot diffs)
      means a process leak, workers spawned and never exiting, and
      seconds_until_limit is when the node dies at that rate. largest_groups
      groups every process by initial call and current function: a leak is
      one large group that keeps growing, and its sample_stack names the code
      that spawned or is holding the processes; process_info on the sample
      shows more. A large group of a pool's workers is normal.
      """)
    else
      err -> error_result(:process_count, err)
    end
  end

  # Atom table pressure — atoms are never GC'd; exhaustion kills the node.
  # Atoms only ever accumulate, so counts across a second show whether
  # something is creating them now, and how long until the table is full.
  # This tool's own atoms don't count: the sample starts once this tool's
  # measured calls in flight are done, and is taken again if one starts
  # during it (a long one would count the node's own atoms as this tool's;
  # see Target.with_footprint/4). The second is split in two: growth in
  # both halves is a steady leak; growth in one may be a one-off, such as a
  # module loading.
  @atom_half_ms 500

  def run(:atom_table) do
    with {:ok, node} <- Target.target(),
         {:ok, limit} <- Target.rpc(:erlang, :system_info, [:atom_limit]),
         {:ok, sample} <- atom_sample(node, 1) do
      %{first_half: first_half, second_half: second_half, seconds: seconds, count: count} = sample
      growth = max(first_half, 0) + max(second_half, 0)
      steady? = first_half > 0 and second_half > 0
      rate = growth / seconds
      seconds_left = if rate > 0, do: round((limit - count) / rate)

      status =
        cond do
          count / limit > 0.5 -> :critical
          steady? and seconds_left < 86_400 -> :critical
          growth > 0 -> :warning
          true -> :ok
        end

      findings =
        %{
          count: count,
          limit: limit,
          growth_per_second: Float.round(rate, 1),
          growing_throughout: steady?
        }
        |> Map.merge(if seconds_left, do: %{seconds_until_full: seconds_left}, else: %{})

      result(:atom_table, status, findings, """
      Atoms are never garbage collected, and the node dies when the table is
      full. growth_per_second is measured over about 1s, not counting atoms
      this tool added. growing_throughout means atoms were created in both
      halves of that second: a steady leak (list_to_atom or binary_to_atom
      on input, String.to_atom/1, binary_to_term without safe), and
      seconds_until_full is when the node dies at that rate. Growth in only
      one half may be a one-off, such as a module loading. Confirm with
      snapshot diffs, then trace_calls on erlang list_to_atom or
      binary_to_atom to find the caller.
      """)
    else
      err -> error_result(:atom_table, err)
    end
  end

  # Where the node's logs go, and whether anything is kept: errors logged
  # before an agent connects are only in a file, if anywhere it can read.
  @no_log_file "Nothing the node logs is kept in a file: errors logged before " <>
                 "recent_errors listens are only on the console, if anywhere. " <>
                 "Start recent_errors with watch_minutes now to catch the next ones."

  @hiding_errors [:critical, :alert, :emergency, :none]
  def run(:logs) do
    with {:ok, {primary, handlers, files}} <- OtpDebugMcp.Errors.log_setup() do
      files =
        for {path, size, modified} <- files do
          %{file: path, size_bytes: size, modified: OtpDebugMcp.Errors.modified_at(modified)}
        end

      findings =
        %{
          primary_level: primary,
          handlers:
            for {id, module, level, writes} <- handlers do
              %{
                id: Format.inspect(id),
                module: Format.inspect(module),
                level: level,
                writes: writes(writes)
              }
            end,
          files: files
        }

      findings =
        case OtpDebugMcp.Errors.ring_logger(nil) do
          {:ok, ring} when is_map(ring) ->
            findings
            |> Map.put(:ring_logger, ring)
            |> then(&if(files == [], do: Map.put(&1, :note, ring_note(ring)), else: &1))

          _ ->
            if files == [], do: Map.put(findings, :note, @no_log_file), else: findings
        end

      status = if primary in @hiding_errors, do: :warning, else: :ok

      result(:logs, status, findings, """
      Where the node's logs go: the primary level (nothing below it is logged
      at all; #{Enum.join(@hiding_errors, ", ")} hide errors), each logger
      handler and where it writes, and the log files found (handlers' files,
      and a release's run_erl console log), with their size and last write.
      recent_errors reads these files' newest error entries, so errors from
      before anyone listened are there. ring_logger, on a node that logs to
      RingLogger (Nerves devices do), is its in-memory buffer: how many
      entries it holds of how many it keeps, and the file it's saved to, if
      any; recent_errors reads its errors too. With no file, only the console has
      them: a terminal, or a container's log (docker logs, kubectl logs).
      Next step: recent_errors; for problems that come and go, start it with
      watch_minutes early, so it catches the next one.
      """)
    else
      err -> error_result(:logs, err)
    end
  end

  # Code that isn't what it should be: modules with old code still loaded
  # after a hot load, the processes still running it, and loaded modules
  # whose .beam on the code path is different or missing
  # (code:module_status/1 looks there, not at the file loaded from). Only processes in the first
  # @max_old_modules modules with old code are looked for.
  @max_old_modules 20
  @stale_code ~S"""
  Old = [M || {M, _} <- code:all_loaded(), erlang:check_old_code(M)],
  InOld = [{M, [P || P <- erlang:processes(),
                     erlang:check_process_code(P, M, [{allow_gc, false}]) =:= true]}
           || M <- lists:sublist(Old, MaxOld)],
  Pids = lists:usort(lists:append([Ps || {_, Ps} <- InOld])),
  Infos = [{P, catch erlang:process_info(P, [registered_name, current_function, initial_call])}
           || P <- lists:sublist(Pids, 20)],
  %% removed: not on the code path, and the file it was loaded from gone
  %% too. (Mix takes Hex's and the build tools' directories off the code
  %% path once the project is built, with their modules still loaded.)
  %% Modules compiled at run time and loaded under a bare name (foil's,
  %% mochiglobal's) never had a file: not counted.
  Disk = [{M, S, F} || {M, F} <- code:all_loaded(), is_list(F),
                       filename:pathtype(F) =:= absolute,
                       S <- [catch code:module_status(M)],
                       S =:= modified orelse (S =:= removed andalso not filelib:is_regular(F))],
  {length(Old), InOld, Infos, Disk}.
  """
  def run(:stale_code) do
    with {:ok, {old_count, in_old, infos, disk}} <-
           remote_eval(@stale_code, MaxOld: @max_old_modules) do
      infos = Map.new(infos, fn {pid, info} -> {pid, format_proc_info(pid, info)} end)

      old =
        for {mod, pids} <- in_old do
          %{module: Format.inspect(mod), processes_in_it: length(pids)}
          |> then(fn m ->
            if pids == [],
              do: m,
              else:
                Map.put(
                  m,
                  :some,
                  for(
                    p <- Enum.take(pids, 5),
                    do: Map.put(infos[p] || %{}, :pid, Format.inspect(p))
                  )
                )
          end)
        end

      # recon, injected by connect, isn't on the node's code path: the
      # tool's own, not the node's. (A release that ships recon has it there.)
      disk =
        Enum.reject(disk, fn {mod, status, _} ->
          status == :removed and mod in Target.recon_modules()
        end)

      out_of_step =
        for {mod, status, file} <- disk do
          %{module: Format.inspect(mod), file: to_string(file), on_disk: status}
        end

      status =
        if Enum.any?(in_old, fn {_, pids} -> pids != [] end) or out_of_step != [],
          do: :warning,
          else: :ok

      findings =
        %{
          modules_with_old_code: old_count,
          old_code: old,
          different_on_disk: out_of_step
        }
        |> then(
          &if(old_count > @max_old_modules,
            do:
              Map.put(
                &1,
                :note,
                "only the first #{@max_old_modules} modules with old code were searched for processes"
              ),
            else: &1
          )
        )

      result(:stale_code, status, findings, """
      Code that isn't what it seems. old_code: modules loaded again while
      running (a hot load: a release upgrade, load_module, a remote shell's
      l/1), whose previous version is still in memory, with the processes
      still running it. Such a process hasn't called into the module by its
      name since the load (a receive loop that calls itself locally does
      that forever), so it runs the old code, and the next load of the
      module kills it. different_on_disk: loaded modules whose .beam on the
      code path differs from the code running (modified: a deploy whose
      files were never loaded, or code loaded by hand that isn't on disk),
      or whose file is gone, from the code path and from where it was
      loaded (removed: a deploy deleted it). A restart loads what's
      on the code path, so for these the running code and a restart's
      differ. Next step: process_info on a process in old code (make its loop call
      itself as ?MODULE:loop, or restart it); module_code on a modified
      module, to see which version is running.
      """)
    else
      err -> error_result(:stale_code, err)
    end
  end

  # The node's connections to other nodes: their type and state, and over
  # a @dist_window_ms window the bytes each sent and received, the bytes
  # waiting to go out and the controller's queue, against the VM's busy
  # limit for a connection. A connection's controller is a port for TCP,
  # a process for TLS and other carriers.
  @dist_window_ms 1_000
  @distribution ~S"""
  Stats = fun(C) when is_port(C) ->
                case inet:getstat(C, [send_oct, recv_oct, send_pend]) of
                  {ok, S} ->
                    Q = case erlang:port_info(C, queue_size) of {queue_size, N} -> N; _ -> 0 end,
                    {port, proplists:get_value(send_oct, S), proplists:get_value(recv_oct, S),
                     proplists:get_value(send_pend, S) + Q};
                  _ -> {port, undefined, undefined, undefined}
                end;
             (C) when is_pid(C) ->
                case erlang:process_info(C, message_queue_len) of
                  {message_queue_len, N} -> {process, undefined, undefined, N};
                  _ -> {process, undefined, undefined, undefined}
                end
          end,
  Ctrl = erlang:system_info(dist_ctrl),
  Before = [{N, Stats(C)} || {N, C} <- Ctrl],
  timer:sleep(Window),
  After = [{N, C, Stats(C)} || {N, C} <- erlang:system_info(dist_ctrl)],
  Info = case net_kernel:nodes_info() of {ok, I} -> I; _ -> [] end,
  {node(), net_kernel:get_net_ticktime(), erlang:system_info(dist_buf_busy_limit),
   Before, After, Info}.
  """
  def run(:distribution) do
    with {:ok, {self_node, tick, busy_limit, before, later, info}} <-
           remote_eval(@distribution, Window: @dist_window_ms) do
      before = Map.new(before)
      info = Map.new(info)
      tool = Node.self()

      connections =
        for {peer, ctrl, {kind, out, in_, pending}} <- later do
          i = Map.get(info, peer, [])
          {_, out0, in0, _} = Map.get(before, peer, {kind, nil, nil, nil})

          %{
            node: Atom.to_string(peer),
            type: i[:type],
            state: i[:state],
            controller: "#{kind} #{Format.inspect(ctrl)}",
            pending_bytes: pending
          }
          |> put_rate(:sent_bytes_per_s, out0, out)
          |> put_rate(:received_bytes_per_s, in0, in_)
          |> then(&if(peer == tool, do: Map.put(&1, :this_tool, true), else: &1))
        end
        |> Enum.sort_by(&{&1[:this_tool] == true, -(&1.pending_bytes || 0)})

      others = Enum.reject(connections, & &1[:this_tool])

      backed_up =
        Enum.filter(
          others,
          &(is_integer(&1.pending_bytes) and &1.pending_bytes >= div(busy_limit, 2))
        )

      pending = Enum.filter(others, &(&1.state == :pending))
      status = if backed_up != [] or pending != [], do: :warning, else: :ok

      result(
        :distribution,
        status,
        %{
          node: Atom.to_string(self_node),
          net_ticktime_s: tick,
          busy_limit_bytes: busy_limit,
          connections: connections
        },
        """
        The node's connections to other nodes, over a #{@dist_window_ms} ms
        window: type (normal, or hidden like this tool's own, marked
        this_tool), state (pending: still being set up, or stuck),
        bytes sent and received per second, and pending_bytes, what's
        waiting to be sent on the connection (for a TCP one, the socket's
        unsent bytes and the port's queue; for TLS and other carriers,
        the controller process's message queue length instead). Past
        busy_limit_bytes (the VM's dist_buf_busy_limit, +zdbbl) the
        connection is busy: every process sending to that node is
        suspended until it drains, so one slow node or a large message
        stalls senders everywhere (long_schedules counts busy_dist_port
        events). A connection with a steady stream far above the others is
        a node shipping big terms or chatty calls. net_ticktime_s: a node
        unresponsive for about that long is disconnected. Next step:
        cluster to compare the nodes; trace_calls on the sending side for
        what is sent.
        """
      )
    else
      err -> error_result(:distribution, err)
    end
  end

  # Largest ETS tables by memory.
  def run(:ets_tables) do
    # ets:info/2 gives memory in words of the target's size: 4 bytes on a
    # 32-bit VM (a Raspberry Pi Zero or a BeagleBone under Nerves), 8 on 64.
    code = """
    {erlang:system_info(wordsize),
     lists:sublist(
       lists:reverse(lists:keysort(2,
         [{ets:info(T, name), ets:info(T, memory), ets:info(T, size), ets:info(T, owner)}
          || T <- ets:all(), ets:info(T, memory) =/= undefined])), 10)}.
    """

    with {:ok, {wordsize, tables}} <- remote_eval(code) do
      top =
        for {name, mem_words, size, owner} <- tables do
          %{
            name: Format.inspect(name),
            bytes: mem_words * wordsize,
            rows: size,
            owner: Format.inspect(owner)
          }
        end

      result(:ets_tables, :ok, top, """
      Ten largest ETS tables (informational). A cache without eviction or a
      table keyed on unbounded input grows forever. Compare against a later
      snapshot to confirm growth, and see what's in one with ets_table.
      """)
    else
      err -> error_result(:ets_tables, err)
    end
  end

  # Port count vs limit (sockets, files — leaks exhaust file descriptors).
  # Every port: its type (the driver, or the external program it runs),
  # owner, write queue and, for inet sockets, bytes waiting to be sent and
  # the peer. Sockets of the socket module (the socket backend) aren't
  # ports, so they're counted apart. Files haven't been ports since OTP 21.
  @ports_scan ~S"""
  Inet = ["tcp_inet", "udp_inet", "sctp_inet"],
  Info = fun(P) ->
    case erlang:port_info(P) of
      undefined -> [];
      I ->
        Name = proplists:get_value(name, I),
        Queue = case erlang:port_info(P, queue_size) of {queue_size, Q} -> Q; _ -> 0 end,
        IsInet = lists:member(Name, Inet),
        Pend = case IsInet andalso (catch inet:getstat(P, [send_pend])) of
                 {ok, [{send_pend, SP}]} -> SP;
                 _ -> 0
               end,
        Peer = case IsInet andalso (catch inet:peername(P)) of {ok, A} -> A; _ -> none end,
        [{P, Name, proplists:get_value(connected, I), proplists:get_value(os_pid, I), Queue, Pend, Peer}]
    end
  end,
  Ports = lists:append([Info(P) || P <- erlang:ports()]),
  Sockets = case catch socket:which_sockets() of
              L when is_list(L) ->
                [{maps:get(owner, I, undefined), maps:get(domain, I, undefined),
                  maps:get(type, I, undefined), maps:get(protocol, I, undefined)}
                 || S <- L, I <- [catch socket:info(S)], is_map(I)];
              _ -> []
            end,
  {Ports, Sockets, erlang:system_info(port_limit), code:root_dir()}.
  """
  # proc_lib processes' initial call is in $initial_call; a plain spawn's
  # is its own.
  @initial_call ~S"""
  Initial = fun(P) ->
    case InitialCall(P) of
      undefined ->
        case erlang:process_info(P, initial_call) of {initial_call, I} -> I; _ -> undefined end;
      I -> I
    end
  end,
  """
  @describe_owners ~S"""
  [{P, Initial(P), catch erlang:process_info(P, [registered_name, current_function, status])}
   || P <- Pids, is_pid(P)].
  """
  def run(:ports) do
    with {:ok, {ports, sockets, limit, root}} <- remote_eval(@ports_scan) do
      count = length(ports)
      ratio = count / limit
      by_type = ports |> Enum.frequencies_by(&port_type/1) |> Enum.sort_by(&(-elem(&1, 1)))

      top_owners =
        ports
        |> Enum.group_by(&elem(&1, 2))
        |> Enum.map(fn {owner, list} -> {owner, list} end)
        |> Enum.sort_by(&(-length(elem(&1, 1))))
        |> Enum.take(5)

      queued =
        ports
        |> Enum.filter(fn {_, _, _, _, q, pend, _} -> q + pend > 0 end)
        |> Enum.sort_by(fn {_, _, _, _, q, pend, _} -> -(q + pend) end)
        |> Enum.take(5)

      # OTP runs helper programs of its own, such as inet_gethost.
      {otp_external, external} =
        ports
        |> Enum.filter(fn {_, _, _, os_pid, _, _, _} -> is_integer(os_pid) end)
        |> Enum.split_with(fn {_, name, _, _, _, _, _} ->
          :lists.prefix(root, to_charlist(name))
        end)

      socket_owners =
        sockets |> Enum.frequencies_by(&elem(&1, 0)) |> Enum.sort_by(&(-elem(&1, 1)))

      owners =
        describe_owners(
          Enum.map(top_owners, &elem(&1, 0)) ++
            Enum.map(queued, &elem(&1, 2)) ++ Enum.map(Enum.take(socket_owners, 5), &elem(&1, 0))
        )

      worst_queue =
        queued |> Enum.map(fn {_, _, _, _, q, pend, _} -> q + pend end) |> Enum.max(fn -> 0 end)

      status =
        cond do
          ratio > 0.8 -> :critical
          ratio > 0.5 or worst_queue >= 1_048_576 -> :warning
          true -> :ok
        end

      findings = %{
        count: count,
        limit: limit,
        by_type: for({type, n} <- Enum.take(by_type, 10), do: %{type: type, count: n}),
        top_owners:
          for {owner, list} <- top_owners do
            %{
              owner: Format.inspect(owner),
              ports: length(list),
              types: Enum.frequencies_by(list, &port_type/1)
            }
            |> Map.merge(Map.get(owners, owner, %{}))
          end,
        write_queues:
          for {port, _, owner, _, q, pend, peer} = entry <- queued do
            %{
              port: Format.inspect(port),
              type: port_type(entry),
              queued_bytes: max(q, pend),
              owner: Format.inspect(owner)
            }
            |> Map.merge(peer_field(peer))
            |> Map.merge(Map.get(owners, owner, %{}))
          end,
        external_programs: %{
          count: length(external),
          otp_helpers: length(otp_external),
          running:
            for {port, name, owner, os_pid, _, _, _} <- Enum.take(external, 10) do
              %{
                port: Format.inspect(port),
                command: to_string(name),
                os_pid: os_pid,
                owner: Format.inspect(owner)
              }
            end
        },
        socket_module_sockets: %{
          count: length(sockets),
          by_kind: sockets |> Enum.frequencies_by(fn {_, d, t, p} -> "#{d}/#{t}/#{p}" end),
          top_owners:
            for {owner, n} <- Enum.take(socket_owners, 5) do
              %{owner: Format.inspect(owner), sockets: n}
              |> Map.merge(Map.get(owners, owner, %{}))
            end
        }
      }

      result(:ports, status, findings, """
      Ports connect the node to the outside: sockets (tcp_inet, udp_inet),
      external programs (open_port, with an os_pid), and port drivers.
      by_type and top_owners say what the ports are and which processes
      hold them: a steadily growing count of one type, or one owner holding
      far more than the rest, is a leak (snapshot diffs show which type and
      owner grow). write_queues are ports with data waiting to be written
      (queued_bytes): a slow peer or no backpressure. owner_blocked means
      the owner is stuck right now in a send that waits until the port
      takes more data, which for a socket is when the peer reads.
      external_programs are OS processes the node started, apart from
      OTP's own helpers (otp_helpers, such as inet_gethost); ones that pile
      up were never closed. Sockets of the socket module (inet_backend
      socket) aren't ports, so they're counted apart, in
      socket_module_sockets. Open files aren't ports since OTP 21. Next
      step: port_info on a port for its details and socket options,
      trace_port for its traffic or, with opened: true, to see who opens
      ports and whether they close them.
      """)
    else
      err -> error_result(:ports, err)
    end
  end

  # Scheduler utilization — the honest CPU number for a BEAM node — for
  # the normal schedulers and both kinds of dirty ones, where NIFs and BIFs
  # that would block a normal scheduler run, with their run queues. Two
  # readings of scheduler_wall_time_all a window apart; its scheduler ids
  # are the normal ones, then dirty CPU, then dirty I/O.
  @scheduler_window_ms 1_000
  @schedulers ~S"""
  erlang:system_flag(scheduler_wall_time, true),
  T0 = lists:sort(erlang:statistics(scheduler_wall_time_all)),
  receive after Window -> ok end,
  T1 = lists:sort(erlang:statistics(scheduler_wall_time_all)),
  Usage = [{Id, case Tot1 - Tot0 of 0 -> 0.0; D -> (A1 - A0) / D end}
           || {{Id, A0, Tot0}, {Id, A1, Tot1}} <- lists:zip(T0, T1)],
  {erlang:system_info(schedulers), erlang:system_info(dirty_cpu_schedulers),
   erlang:system_info(dirty_cpu_schedulers_online), erlang:system_info(dirty_io_schedulers),
   Usage, erlang:statistics(run_queue_lengths_all)}.
  """
  def run(:schedulers) do
    with {:ok, {normal, dirty_cpu, dirty_cpu_online, dirty_io, usage, queues}} <-
           remote_eval(@schedulers, Window: @scheduler_window_ms) do
      {normal_usage, rest} = Enum.split(usage, normal)
      {cpu_usage, io_usage} = Enum.split(rest, dirty_cpu)
      {normal_queues, dirty_queues} = Enum.split(queues, normal)

      per_sched =
        for {id, u} <- normal_usage, do: %{scheduler: id, usage: Float.round(u, 3)}

      busy = Enum.count(per_sched, &(&1.usage > 0.8))

      dirty_cpu_busy =
        dirty_summary(Enum.take(cpu_usage, dirty_cpu_online), Enum.at(dirty_queues, 0, 0))

      dirty_io_busy = dirty_summary(io_usage, Enum.at(dirty_queues, 1, 0))

      status =
        cond do
          busy == length(per_sched) and busy > 0 -> :warning
          dirty_cpu_busy.saturated -> :warning
          true -> :ok
        end

      findings = %{
        normal: per_sched,
        normal_run_queue: Enum.sum(normal_queues),
        dirty_cpu: Map.put(dirty_cpu_busy, :schedulers, dirty_cpu_online),
        dirty_io: Map.put(dirty_io_busy, :schedulers, dirty_io)
      }

      result(
        :schedulers,
        status,
        Map.update!(findings, :dirty_cpu, &Map.delete(&1, :saturated))
        |> Map.update!(:dirty_io, &Map.delete(&1, :saturated)),
        """
        Scheduler utilization over a 1s window: the time each scheduler was
        busy, which unlike OS CPU% excludes busy-wait spinning. normal are the
        schedulers that run Erlang code; all of them near 1.0 is genuine CPU
        saturation, one pegged with the rest idle often a process stuck in
        native code (see long_schedules). dirty_cpu and dirty_io are the
        schedulers dirty NIFs and BIFs run on, so they can't block a normal
        one; their run_queue counts jobs waiting for one. A dirty CPU
        run_queue that stays above zero with its schedulers near 1.0 means
        more dirty work than they can do: callers wait for every dirty NIF
        call. dirty_io is busy while I/O NIFs wait, which costs no CPU.
        scheduler_time says what busy schedulers spend the time on (Erlang
        code, garbage collection, ports).
        """
      )
    else
      err -> error_result(:schedulers, err)
    end
  end

  # Where the schedulers' time goes, from microstate accounting: the
  # counters of every VM thread over a window, by thread type and state.
  # Turned on for the window if it's off, and left on, and not reset, if
  # someone else is using it.
  @scheduler_time_ms 2_000
  @msacc ~S"""
  Was = erlang:system_flag(microstate_accounting, true),
  Before = erlang:statistics(microstate_accounting),
  timer:sleep(Window),
  After = erlang:statistics(microstate_accounting),
  case Was of
    false -> erlang:system_flag(microstate_accounting, false);
    true -> ok
  end,
  {Was, Before, After}.
  """
  def run(:scheduler_time) do
    with {:ok, {was_on, before, later}} <- remote_eval(@msacc, Window: @scheduler_time_ms),
         true <-
           (is_list(before) and is_list(later)) or
             {:error, "microstate accounting was turned off during the window"} do
      sums = msacc_sums(before, later)

      by_type =
        Map.new(sums, fn {type, {threads, counters}} ->
          {type, msacc_shares(threads, counters)}
        end)

      {gc_share, gc_schedulers} = gc_share(sums)
      status = if gc_share >= 0.3 and gc_schedulers >= 0.5, do: :warning, else: :ok

      # Thread types that did next to nothing are left out, but for the
      # normal schedulers.
      shown = Map.filter(by_type, fn {type, t} -> type == :scheduler or t.busy >= 0.01 end)

      findings =
        %{
          window_ms: @scheduler_time_ms,
          by_thread_type: shown,
          gc_share_of_work: gc_share,
          gc_schedulers: gc_schedulers
        }
        |> then(
          &if(was_on,
            do:
              Map.put(
                &1,
                :note,
                "microstate accounting was already on; it's left on, and not reset"
              ),
            else: &1
          )
        )

      result(:scheduler_time, status, findings, """
      Where each kind of VM thread spent the #{@scheduler_time_ms} ms window,
      from microstate accounting (turned on only for the window). busy is
      the share of time not asleep, over all the type's threads; types busy
      under 1% are left out, but for the normal schedulers. work splits the
      busy time, adding up to 1: emulator is running Erlang code (with
      BIFs, NIFs and sends, unless the VM was built with extra states), gc
      garbage collection, port running port drivers (sockets, files),
      check_io polling for I/O, aux timers and deferred work, other the
      rest, including schedulers busy-waiting for work: high other with
      little emulator is spinning, not load. scheduler is the normal
      schedulers, dirty_cpu_scheduler and dirty_io_scheduler run dirty NIFs
      and BIFs, poll does I/O polling. Large heaps are collected on the
      dirty CPU schedulers, so gc_share_of_work is garbage collection's
      share of the work of both, and gc_schedulers the schedulers' worth
      of time it took (1.0: one scheduler collecting all the time). A
      share of 0.3 or more, taking half a scheduler or more, means a third
      of the work is collecting garbage, from big heaps or many
      short-lived terms. Find the processes with process_info's
      garbage_collection, or profile's memory column. Next
      step: if emulator dominates, top_reductions and profile say which
      code runs.
      """)
    else
      err -> error_result(:scheduler_time, err)
    end
  end

  # Processes that held a scheduler for longer than @long_schedule_ms
  # without yielding, garbage collections longer than @long_gc_ms, and
  # processes suspended sending to a busy port, over a window. On OTP 28+
  # this runs in a trace session of its own (trace:system/3, which OTP 27's
  # sessions don't have yet), so the node's system_monitor, which only one
  # process can hold, isn't touched; before OTP 28 it uses system_monitor
  # itself, and only if nobody holds it. Erlang code yields well within
  # @long_schedule_ms, so what holds a scheduler that long is native code.
  @long_schedule_ms 10
  @long_gc_ms 50
  @monitor_window_ms 2_000
  @monitor_events 1_000
  @system_monitor ~S"""
  Sessions = code:ensure_loaded(trace) =:= {module, trace}
             andalso erlang:function_exported(trace, system, 3),
  Start = case Sessions of
    true ->
      S = trace:session_create(otp_debug_mcp_monitor, self(), []),
      [ok = trace:system(S, K, V) || {K, V} <- [{long_schedule, LongSchedule}, {long_gc, LongGc},
                                               {busy_port, true}, {busy_dist_port, true}]],
      {session, fun() -> trace:session_destroy(S) end};
    false ->
      case erlang:system_monitor() of
        undefined ->
          erlang:system_monitor(self(), [{long_schedule, LongSchedule}, {long_gc, LongGc},
                                         busy_port, busy_dist_port]),
          Me = self(),
          {system_monitor, fun() ->
            case erlang:system_monitor() of
              {Me, _} -> erlang:system_monitor(undefined);
              _ -> ok
            end
          end};
        {Holder, _} ->
          {held, Holder}
      end
  end,
  case Start of
    {held, H} ->
      {held, H, catch erlang:process_info(H, [registered_name, current_function])};
    {How, Stop} ->
      Deadline = erlang:monotonic_time(millisecond) + Window,
      Collect = fun C(N, Acc) when N >= MaxEvents -> Acc;
                    C(N, Acc) ->
                      Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
                      receive {monitor, Who, Kind, Info} -> C(N + 1, [{Who, Kind, Info} | Acc])
                      after Left -> Acc
                      end
                end,
      Events = lists:reverse(Collect(0, [])),
      Stop(),
      Flush = fun F() -> receive {monitor, _, _, _} -> F() after 0 -> ok end end,
      Flush(),
      Who = lists:usort([W || {W, _, _} <- Events, is_pid(W) orelse is_port(W)]
                        ++ [I || {_, K, I} <- Events, K =:= busy_port orelse K =:= busy_dist_port, is_port(I)]),
      Describe = fun(P) when is_pid(P) ->
                       {P, Initial(P),
                        catch erlang:process_info(P, [registered_name, current_function])};
                    (P) ->
                       {P, port, catch [erlang:port_info(P, name), erlang:port_info(P, connected)]}
                 end,
      {How, Events, [Describe(P) || P <- Who]}
  end.
  """
  def run(:long_schedules) do
    bindings = [
      LongSchedule: @long_schedule_ms,
      LongGc: @long_gc_ms,
      Window: @monitor_window_ms,
      MaxEvents: @monitor_events
    ]

    case remote_eval(@supervisor_funs <> @initial_call <> @system_monitor, bindings) do
      {:ok, {:held, holder, info}} ->
        result(
          :long_schedules,
          :ok,
          %{
            skipped: "the node's system_monitor is held by #{Format.inspect(holder)}",
            holder: format_proc_info(holder, info)
          },
          """
          Not measured: this node predates OTP 28, whose trace sessions can
          watch for long schedules by themselves, so it needs the node's
          system_monitor, and another process holds it, perhaps someone's
          monitoring. Taking it over would end theirs.
          """
        )

      {:ok, {how, events, processes}} ->
        long_schedules_result(how, events, processes, target_wordsize(events))

      err ->
        error_result(:long_schedules, err)
    end
  end

  # Memory the OS charges the node, against what the VM's allocators hold.
  # The difference is memory they don't manage: what NIFs and drivers
  # allocate with malloc, thread stacks, the emulator's own code. Resident
  # memory (RSS) alone isn't enough: memory nobody touches, which leaked
  # memory is, gets compressed or swapped out under memory pressure and
  # leaves RSS, so a leak can stop showing there at all. So: macOS's
  # physical footprint, which counts compressed and swapped memory too
  # (`footprint`, else `ps`'s RSS); on Linux VmRSS plus VmSwap from /proc,
  # without running anything; elsewhere `ps`'s RSS.
  @os_memory ~S"""
  Pid = os:getpid(),
  Ps = fun() ->
         case string:to_integer(string:trim(os:cmd("ps -o rss= -p " ++ Pid))) of
           {Kb, []} when is_integer(Kb) -> {ok, Kb * 1024, "rss (ps)"};
           _ -> unavailable
         end
       end,
  case os:type() of
    {unix, linux} ->
      case file:read_file("/proc/self/status") of
        {ok, Status} ->
          Kb = fun(Key) ->
                 case re:run(Status, Key ++ ":\\s+(\\d+) kB", [{capture, all_but_first, list}]) of
                   {match, [N]} -> list_to_integer(N);
                   nomatch -> 0
                 end
               end,
          {ok, (Kb("VmRSS") + Kb("VmSwap")) * 1024, "VmRSS + VmSwap"};
        _ -> Ps()
      end;
    {unix, darwin} ->
      Out = os:cmd("footprint -p " ++ Pid ++ " --format bytes 2>/dev/null"),
      case re:run(Out, "phys_footprint: (\\d+) B", [{capture, all_but_first, list}]) of
        {match, [B]} -> {ok, list_to_integer(B), "phys_footprint"};
        nomatch -> Ps()
      end;
    {unix, _} ->
      Ps();
    _ ->
      unavailable
  end.
  """
  def run(:native_memory) do
    with {:ok, {:ok, os_bytes, measure}} <- os_memory(),
         {:ok, allocated} <- Target.rpc(:recon_alloc, :memory, [:allocated]),
         {:ok, total} <- Target.rpc(:erlang, :memory, [:total]) do
      outside = os_bytes - allocated

      status = if outside > max(512 * 1024 * 1024, div(os_bytes, 2)), do: :warning, else: :ok

      result(
        :native_memory,
        status,
        %{
          os_memory_bytes: os_bytes,
          os_memory_measure: to_string(measure),
          vm_allocated_bytes: allocated,
          erlang_memory_total_bytes: total,
          outside_vm_bytes: outside
        },
        """
        os_memory_bytes is the memory the OS charges the node, measured as
        os_memory_measure says: macOS's phys_footprint, or VmRSS + VmSwap on
        Linux, both of which count memory compressed or swapped out, as
        leaked memory nobody touches soon is; rss (ps) where neither is
        available, which under memory pressure can miss a leak entirely.
        vm_allocated_bytes is what the VM's allocators hold (see
        allocator_fragmentation), which contains everything erlang:memory()
        reports. outside_vm_bytes is the difference: memory the VM doesn't
        manage, which erlang:memory() never shows. Part of it is always
        there: thread stacks, the emulator's own code, shared libraries;
        tens of MB is normal. The rest is what NIFs and drivers allocate
        themselves with malloc. It can be negative, since the allocators
        count memory the OS hasn't backed yet. One reading says little: a
        native leak is outside_vm_bytes that keeps growing, which snapshot
        diffs show (native_memory_delta_mb). Then native_code lists the
        native libraries the node can load, and long_schedules and profile
        can point at the NIF that's called.
        """
      )
    else
      {:ok, :unavailable} ->
        result(
          :native_memory,
          :ok,
          %{skipped: "the node's OS memory isn't available on this OS"},
          ""
        )

      err ->
        error_result(:native_memory, err)
    end
  end

  # The native libraries the node can load: in each application's priv
  # directory, OTP's own apart, since every node has crypto's; and the port
  # drivers loaded now. Which modules are NIFs only their .beam files say
  # (module_code marks them).
  @native_code ~S"""
  Root = code:root_dir(),
  Libs = [{App, filename:dirname(Priv), Files, lists:prefix(Root, Priv)}
          || {App, _, _} <- application:loaded_applications(),
             Priv <- [code:priv_dir(App)], is_list(Priv),
             Files <- [filelib:wildcard(filename:join(Priv, "**/*.{so,dylib,dll}"))],
             Files =/= []],
  {Libs, catch erl_ddll:loaded_drivers()}.
  """
  def run(:native_code) do
    with {:ok, {libs, drivers}} <- remote_eval(@native_code) do
      {otp, own} = Enum.split_with(libs, &elem(&1, 3))

      result(
        :native_code,
        :ok,
        %{
          native_libraries:
            for {app, dir, files, _} <- own do
              %{
                app: Format.inspect(app),
                files: Enum.map(files, &Path.relative_to(to_string(&1), to_string(dir)))
              }
            end,
          otp_apps_with_native_libraries: Enum.map(otp, &Format.inspect(elem(&1, 0))),
          loaded_drivers:
            case drivers do
              {:ok, names} -> Enum.map(names, &to_string/1)
              _ -> []
            end
        },
        """
        Native code the node can run, outside OTP's own: native_libraries are
        the shared libraries in each application's priv directory, where NIF
        libraries live (Rustler, elixir_make and rebar3 port compilers put
        them there), and loaded_drivers the port drivers loaded now.
        otp_apps_with_native_libraries are OTP's (crypto and others), on every
        node. A crash in native code takes the whole node down, so these are
        the first suspects for one; a long schedule or native memory growth
        points at them too. module_code on a module marks the functions that
        are NIFs.
        """
      )
    else
      err -> error_result(:native_code, err)
    end
  end

  # The sockets moving the most bytes, sent and received, over a window:
  # recon:inet_window over inet sockets (ports). Sockets of the socket
  # module aren't covered.
  @socket_window_ms 1_000
  @socket_details ~S"""
  [{P, catch inet:peername(P), catch inet:sockname(P), catch erlang:port_info(P, connected)} || P <- Ports].
  """
  def run(:socket_traffic) do
    with {:ok, top} <- Target.rpc(:recon, :inet_window, [:oct, 5, @socket_window_ms], 10_000),
         top = Enum.filter(top, fn {_, bytes, _} -> bytes > 0 end),
         {:ok, details} <- remote_eval(@socket_details, Ports: Enum.map(top, &elem(&1, 0))) do
      details = Map.new(details, fn {p, peer, local, owner} -> {p, {peer, local, owner}} end)
      owners = describe_owners(for {_, {_, _, {:connected, o}}} <- details, do: o)

      sockets =
        for {port, bytes, totals} <- top do
          {peer, local, owner} = Map.get(details, port, {nil, nil, nil})
          owner = with {:connected, o} <- owner, do: o, else: (_ -> nil)

          %{
            port: Format.inspect(port),
            bytes_per_s: round(bytes * 1000 / @socket_window_ms),
            recv_bytes_total: totals[:recv_oct],
            send_bytes_total: totals[:send_oct],
            owner: Format.inspect(owner)
          }
          |> Map.merge(peer_field(with {:ok, a} <- peer, do: a, else: (_ -> :none)))
          |> Map.merge(
            case local do
              {:ok, {ip, p}} -> %{local: "#{:inet.ntoa(ip)}:#{p}"}
              _ -> %{}
            end
          )
          |> Map.merge(Map.get(owners, owner, %{}))
        end

      result(:socket_traffic, :ok, sockets, """
      The inet sockets that sent and received the most bytes over a 1s
      window (informational: something is always on top), with their peer,
      local address and owner: a chatty client, a hot upstream, or a
      replication stream. Sockets of the socket module aren't covered.
      """)
    else
      err -> error_result(:socket_traffic, err)
    end
  end

  # Busiest processes by reductions (CPU) over a sampling window.
  def run(:top_reductions) do
    with {:ok, top} <- Target.rpc(:recon, :proc_window, [:reductions, 5, 1_000], 10_000) do
      hogs =
        for {pid, reds, info} <- top do
          %{pid: Format.inspect(pid), reductions_per_s: reds, info: format_proc_info(pid, info)}
        end

      result(:top_reductions, :ok, hogs, """
      Top CPU consumers over a 1s window (informational — something is always
      at the top). When the schedulers check shows saturation, these are the
      processes using the CPU. Otherwise, a process far above the rest is
      still worth a look: a producer flooding another process's mailbox,
      or a busy loop.
      """)
    else
      err -> error_result(:top_reductions, err)
    end
  end

  # -- Helpers -------------------------------------------------------------------

  # Each port's type and owner, for snapshots: lighter than the ports
  # check's scan.
  @port_owners ~S"""
  [{N, O, X} || P <- erlang:ports(),
                {name, N} <- [erlang:port_info(P, name)],
                {connected, O} <- [erlang:port_info(P, connected)],
                X <- [case erlang:port_info(P, os_pid) of {os_pid, Os} -> Os; _ -> undefined end]].
  """
  @doc "The node's ports counted by type and by owner, for snapshots."
  def port_counts do
    with {:ok, ports} <- remote_eval(@port_owners) do
      {:ok,
       %{
         by_type:
           Enum.frequencies_by(ports, fn {n, _, x} -> port_type({nil, n, nil, x, 0, 0, nil}) end),
         by_owner: Enum.frequencies_by(ports, &elem(&1, 1))
       }}
    end
  end

  @doc "Names and initial calls of processes owning ports, for snapshot diffs."
  def owners(pids), do: describe_owners(pids)

  # A port's type: its driver's name, or for an external program the
  # program, without its arguments or directory.
  defp port_type({_, name, _, os_pid, _, _, _}) when is_integer(os_pid) do
    program = name |> to_string() |> String.split(" ", parts: 2) |> hd() |> Path.basename()
    "external: #{program}"
  end

  defp port_type({_, name, _, _, _, _, _}), do: to_string(name)

  defp peer_field({ip, port}) when is_tuple(ip), do: %{peer: "#{:inet.ntoa(ip)}:#{port}"}
  defp peer_field(_), do: %{}

  # The name and initial call of each owner process, for the findings.
  defp describe_owners(pids) do
    case remote_eval(@supervisor_funs <> @initial_call <> @describe_owners,
           Pids: Enum.uniq(Enum.filter(pids, &is_pid/1))
         ) do
      {:ok, list} ->
        Map.new(list, fn {pid, initial, info} -> {pid, owner_fields(initial, info)} end)

      _ ->
        %{}
    end
  end

  defp owner_fields(initial, info) when is_list(info) do
    name = info[:registered_name]

    %{owner_initial_call: Format.inspect(initial)}
    |> put_if(:owner_name, Format.inspect(name), is_atom(name) and name not in [nil, []])
    |> put_if(
      :owner_blocked,
      "in #{Format.inspect(info[:current_function])}, until the port takes more data",
      blocked_sending?(info)
    )
  end

  defp owner_fields(initial, _info), do: %{owner_initial_call: Format.inspect(initial)}

  # A sender to a full inet socket waits in prim_inet:send for the reply
  # the socket gives once it takes more; one sending to another busy port
  # is suspended.
  defp blocked_sending?(info) do
    info[:status] == :suspended or match?({:prim_inet, :send, _}, info[:current_function])
  end

  defp put_if(map, key, value, true), do: Map.put(map, key, value)
  defp put_if(map, _key, _value, false), do: map

  @doc "The memory the OS charges the node, and how it was measured."
  def os_memory, do: remote_eval(@os_memory)

  defp dirty_summary([], queue),
    do: %{usage_avg: 0.0, usage_max: 0.0, run_queue: queue, saturated: false}

  defp dirty_summary(usage, queue) do
    values = Enum.map(usage, &elem(&1, 1))
    avg = Enum.sum(values) / length(values)

    %{
      usage_avg: Float.round(avg, 3),
      usage_max: Float.round(Enum.max(values), 3),
      run_queue: queue,
      saturated: avg > 0.8 and queue > 0
    }
  end

  # A long_gc event's heap_size is in the target's words. Asked only when
  # there is one to convert.
  defp target_wordsize(events) do
    if Enum.any?(events, &match?({_, :long_gc, _}, &1)) do
      case Target.rpc(:erlang, :system_info, [:wordsize]) do
        {:ok, w} when w in [4, 8] -> w
        _ -> nil
      end
    end
  end

  defp long_schedules_result(how, events, processes, wordsize) do
    who = Map.new(processes, fn {pid, initial, info} -> {pid, {initial, info}} end)

    # This tool's own remote calls run in erpc processes.
    ours? = fn pid ->
      match?({:erpc, _, _}, elem(Map.get(who, pid, {nil, nil}), 0)) or
        match?({:rpc, _, _}, elem(Map.get(who, pid, {nil, nil}), 0))
    end

    events = Enum.reject(events, fn {w, _, _} -> is_pid(w) and ours?.(w) end)

    long =
      for {w, :long_schedule, info} <- events do
        {w, info[:timeout], info[:in], info[:out]}
      end
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {w, list} ->
        times = Enum.map(list, &elem(&1, 1))
        {_, _, inn, out} = Enum.max_by(list, &elem(&1, 1))

        %{
          pid: Format.inspect(w),
          times: length(list),
          max_ms: Enum.max(times),
          total_ms: Enum.sum(times),
          scheduled_in: Format.inspect(inn),
          scheduled_out: Format.inspect(out)
        }
        |> Map.merge(describe_process(w, who))
      end)
      |> Enum.sort_by(&(-&1.max_ms))

    gcs =
      for {w, :long_gc, info} <- events do
        heap = info[:heap_size]

        %{
          pid: Format.inspect(w),
          ms: info[:timeout],
          heap_words: heap,
          heap_bytes: if(is_integer(heap) and is_integer(wordsize), do: heap * wordsize)
        }
        |> Map.merge(describe_process(w, who))
      end
      |> Enum.sort_by(&(-&1.ms))
      |> Enum.take(5)

    busy =
      for {w, kind, port} <- events, kind in [:busy_port, :busy_dist_port] do
        {kind, w, port}
      end
      |> Enum.frequencies()
      |> Enum.map(fn {{kind, w, port}, n} ->
        %{kind: kind, pid: Format.inspect(w), port: Format.inspect(port), times: n}
        |> Map.merge(describe_process(w, who))
        |> Map.merge(describe_port(port, who))
      end)

    worst = long |> Enum.map(& &1.max_ms) |> Enum.max(fn -> 0 end)

    status =
      cond do
        worst >= 100 -> :critical
        long != [] or gcs != [] or busy != [] -> :warning
        true -> :ok
      end

    result(
      :long_schedules,
      status,
      %{
        watched_ms: @monitor_window_ms,
        via: if(how == :session, do: "its own trace session", else: "the node's system_monitor"),
        long_schedules: long,
        long_gcs: gcs,
        busy_ports: busy
      },
      """
      Over a #{div(@monitor_window_ms, 1000)}s window: processes that held a
      scheduler for more than #{@long_schedule_ms} ms without yielding
      (long_schedules), garbage collections longer than #{@long_gc_ms} ms,
      and processes suspended because a port they send to was busy. Erlang
      code runs out of its reductions and yields well within a millisecond,
      so a long schedule is native code, a NIF or a BIF, that ran for
      max_ms without returning. scheduled_in and scheduled_out are the
      functions the process was in when it was scheduled in and out (the
      Erlang code around the call, or undefined), not the NIF. A NIF that
      runs this long blocks every other process on its scheduler, so latency
      spikes for all of them; it should finish within about 1 ms, yield
      (enif_schedule_nif) or run as a dirty NIF. Next step: module_code on
      the process's modules marks which functions are NIFs, and trace_calls
      or profile on them shows which call takes how long. A long_gc names a
      process with a large heap; busy_ports a port that can't keep up with
      its senders.
      """
    )
  end

  defp describe_process(pid, who) when is_pid(pid) do
    case Map.get(who, pid) do
      {initial, info} when is_list(info) ->
        %{
          initial_call: Format.inspect(initial),
          current_function: Format.inspect(info[:current_function])
        }
        |> then(fn m ->
          case info[:registered_name] do
            name when is_atom(name) and name != [] -> Map.put(m, :name, Format.inspect(name))
            _ -> m
          end
        end)

      _ ->
        %{exited: true}
    end
  end

  defp describe_process(port, who), do: describe_port(port, who)

  # A port in a long_schedules event: its driver or program, and owner.
  defp describe_port(port, who) when is_port(port) do
    case Map.get(who, port) do
      {:port, [{:name, name}, {:connected, owner}]} ->
        %{port_type: to_string(name), port_owner: Format.inspect(owner)}

      _ ->
        %{}
    end
  end

  defp describe_port(_other, _who), do: %{}

  @doc "Erlang funs InitialCall/1 and History/1, for code evaluated on the target."
  def supervisor_funs, do: @supervisor_funs

  @doc "Erlang fun Initial/1 (after supervisor_funs/0), a process's initial call."
  def initial_call_fun, do: @initial_call

  @doc "Erlang fun SysSafe/1, for code evaluated on the target."
  def sys_safe_fun, do: @sys_safe

  @doc """
  The registered name, strategy and summarized restart history of
  supervisor `sup`, for supervision_tree. Without the history if its state
  can't be read as a supervisor's.
  """
  def restart_history(sup) do
    case remote_eval(@supervisor_funs <> @restart_history, Sup: sup) do
      {:ok, {name, history}} -> Map.merge(registered(name), history_fields(history))
      _ -> %{}
    end
  end

  defp registered(:undefined), do: %{}
  defp registered(name), do: %{name: Format.inspect(name)}

  defp history_fields({now, {kind, strategy, intensity, period, restarts}}) do
    %{kind: kind, strategy: strategy, restarts: restart_summary(now, intensity, period, restarts)}
  end

  defp history_fields(:unresponsive) do
    %{
      restarts:
        "unavailable: the supervisor didn't answer within 1s, usually because " <>
          "it is blocked starting a child whose init hangs"
    }
  end

  defp history_fields(_), do: %{}

  @doc """
  A supervisor's restart history, as read by History/1, summarized. `now`
  is the target's `erlang:monotonic_time(second)`.
  """
  def restart_summary(now, intensity, period, restarts) do
    in_window = Enum.count(restarts, &(&1 >= now - period))

    %{
      max_restarts: intensity,
      max_seconds: period,
      restarts_in_window: in_window,
      last_restart_seconds_ago: if(restarts != [], do: now - Enum.max(restarts)),
      at_limit: in_window > 0 and in_window >= intensity
    }
  end

  @mib 1_048_576

  @doc false
  # Fragmentation matters in absolute terms: a small node with half its
  # allocated memory unused is normal.
  def fragmentation_status(unused, usage) do
    cond do
      unused >= 2_048 * @mib and usage < 0.4 -> :critical
      unused >= 512 * @mib and usage < 0.6 -> :warning
      true -> :ok
    end
  end

  # Per allocator type (summing its instances), the five holding the most
  # allocated-but-unused memory.
  defp allocator_slack(instances) do
    instances
    |> Enum.group_by(fn {{alloc, _n}, _props} -> alloc end, fn {_key, props} -> props end)
    |> Enum.map(fn {alloc, props} ->
      sum = fn key -> props |> Enum.map(&Keyword.get(&1, key, 0)) |> Enum.sum() end
      allocated = sum.(:sbcs_carriers_size) + sum.(:mbcs_carriers_size)
      used = sum.(:sbcs_block_size) + sum.(:mbcs_block_size)

      %{
        allocator: alloc,
        instances: length(props),
        allocated_bytes: allocated,
        used_bytes: used,
        unused_bytes: allocated - used,
        usage: if(allocated > 0, do: Float.round(used / allocated, 3), else: 1.0)
      }
      |> Map.merge(
        if alloc == :ll_alloc,
          do: %{note: "long-lived data, which keeps its carriers by design: not fragmentation"},
          else: %{}
      )
    end)
    |> Enum.sort_by(& &1.unused_bytes, :desc)
    |> Enum.take(5)
  end

  # Atom growth in two halves of about a second, less this tool's own,
  # sampled once none of this tool's measured calls are running; taken
  # again (once) if one started during it.
  defp atom_sample(node, retries) do
    Target.await_footprint(node, 10_000)
    calls = Target.measured_calls(node)
    started = System.monotonic_time(:microsecond)

    with {:ok, count0} <- atom_count(),
         :ok <- Process.sleep(@atom_half_ms),
         {:ok, count1} <- atom_count(),
         mid = System.monotonic_time(:microsecond),
         :ok <- Process.sleep(@atom_half_ms),
         {:ok, count2} <- atom_count() do
      if Target.measured_calls(node) != calls and retries > 0 do
        atom_sample(node, retries - 1)
      else
        Target.await_footprint(node)
        ours_total = Target.footprint_since(node, started).atoms
        ours_second = Target.footprint_since(node, mid).atoms

        {:ok,
         %{
           first_half: count1 - count0 - (ours_total - ours_second),
           second_half: count2 - count1 - ours_second,
           seconds: (System.monotonic_time(:microsecond) - started) / 1_000_000,
           count: count2
         }}
      end
    end
  end

  defp atom_count, do: Target.rpc(:erlang, :system_info, [:atom_count])

  defp held_binaries([{pid, _bytes, _info} | _]) do
    case remote_eval(@sys_safe <> @held_binaries, Pid: pid) do
      {:ok, {n, kept, pinned}} when n > 0 ->
        %{
          held_binaries: %{
            sampled: n,
            bytes_kept: kept,
            bytes_pinned: pinned,
            looks_like:
              if(pinned > 4 * kept,
                do:
                  "slices pinning larger binaries: binary:copy/1 the slices before keeping them",
                else: "whole binaries accumulating: bound what the process keeps"
              )
          }
        }

      _ ->
        %{}
    end
  end

  defp held_binaries(_), do: %{}

  defp app_name({:ok, app}), do: app
  defp app_name(_), do: nil

  # Which children are restarting: compare each supervisor's children in
  # two samples taken @sample_ms apart. Dynamic supervisors' children have
  # no stable ids to compare by.
  defp sample_restarting_children(sups) do
    {static, dynamic} =
      sups
      |> Enum.take(@max_sampled)
      |> Enum.split_with(&(&1.kind == :static and &1.strategy != :simple_one_for_one))

    before = Map.new(static, &{&1.raw_pid, children_by_id(&1.raw_pid)})

    # Monitoring a child is passive, and a child that dies during the sample
    # tells us why, stack trace included.
    monitors =
      for {_sup, children} <- before,
          children,
          {_id, {pid, _}} <- children,
          is_pid(pid),
          into: %{},
          do: {Process.monitor(pid), pid}

    if static != [], do: Process.sleep(@sample_ms)
    reasons = collect_exit_reasons(monitors)

    sampled =
      Map.new(static, fn sup ->
        changed = changed(before[sup.raw_pid], children_by_id(sup.raw_pid), reasons)
        {sup.raw_pid, %{restarting_children: changed}}
      end)

    Enum.reduce(dynamic, sampled, fn sup, acc ->
      Map.put(acc, sup.raw_pid, %{
        restarting_children: "not sampled: a dynamic supervisor's children have no stable ids"
      })
    end)
  end

  defp children_by_id(sup) do
    case Target.rpc(:supervisor, :which_children, [sup], 2_000) do
      {:ok, children} when is_list(children) ->
        Map.new(children, fn {id, pid, _type, mods} -> {id, {pid, mods}} end)

      _ ->
        nil
    end
  end

  defp collect_exit_reasons(monitors) do
    Map.new(monitors, fn {ref, pid} ->
      receive do
        {:DOWN, ^ref, :process, _, reason} -> {pid, reason}
      after
        0 ->
          Process.demonitor(ref, [:flush])
          {pid, nil}
      end
    end)
  end

  defp changed(nil, _, _), do: "unavailable: which_children failed"
  defp changed(_, nil, _), do: "unavailable: which_children failed"

  defp changed(before, now, reasons) do
    for {id, {pid, mods}} <- now,
        {old_pid, _} = Map.get(before, id, {nil, nil}),
        pid != old_pid or pid == :restarting do
      %{
        id: Format.inspect(id),
        modules: Format.inspect(mods),
        pid_before: Format.inspect(old_pid),
        pid_now: Format.inspect(pid)
      }
      |> Map.merge(exit_reason(reasons[old_pid]))
    end
  end

  defp exit_reason(nil), do: %{}

  # In Erlang syntax and depth-limited, like trace lines.
  defp exit_reason(reason),
    do: %{exit_reason: Format.erlang(~c"~9999tP", [reason, 20], chars_limit: 1500)}

  # The logs note for a node with no log file that logs to RingLogger.
  defp ring_note(ring) do
    kept = if ring[:max_size], do: " (it keeps the last #{ring.max_size})", else: ""

    saved =
      if ring[:persist_path],
        do: ", saved to #{ring.persist_path} now and then",
        else: ", lost when the node restarts: no persist_path is set"

    "No file, but RingLogger holds #{ring.entries_in_buffer} entries in memory#{kept}" <>
      "#{saved}. recent_errors reads its errors, from before anyone listened."
  end

  @doc """
  Evaluate an Erlang expression string on the target, with `bindings` as
  its variables (e.g. `[Pid: pid]`). Used by checks and the eval tool.
  """
  def remote_eval(code, bindings \\ []) do
    # A list of bindings is an orddict to erl_eval, so it must be sorted.
    with {:ok, tokens, _} <- :erl_scan.string(String.to_charlist(code)),
         {:ok, exprs} <- :erl_parse.parse_exprs(tokens),
         {:ok, {:value, value, _binds}} <-
           Target.rpc(:erl_eval, :exprs, [exprs, Enum.sort(bindings)], 15_000) do
      {:ok, value}
    else
      {:error, _} = err -> err
      err -> {:error, err}
    end
  end

  # recon's attribute list mixes {key, value} pairs with a bare registered
  # name atom as the first element. Its initial_call for a proc_lib process
  # (every gen_server, supervisor, Task, Gleam actor...) is proc_lib's own
  # wrapper, so it's replaced by the real one.
  @doc false
  def format_proc_info(pid, info) when is_list(info) do
    info =
      case List.keyfind(info, :initial_call, 0) do
        {:initial_call, {:proc_lib, _, _}} ->
          case Target.rpc(:proc_lib, :translate_initial_call, [pid]) do
            {:ok, real} -> List.keystore(info, :initial_call, 0, {:initial_call, real})
            _ -> info
          end

        _ ->
          info
      end

    Enum.reduce(info, %{}, fn
      {k, v}, acc when is_atom(k) -> Map.put(acc, k, Format.inspect(v))
      name, acc when is_atom(name) -> Map.put(acc, :registered_name, Format.inspect(name))
      other, acc -> Map.put(acc, :extra, Format.inspect(other))
    end)
  end

  def format_proc_info(_pid, other), do: Format.inspect(other)

  # Per thread type: its thread count, and each state's counter growth
  # over the window, summed over its threads.
  defp msacc_sums(before, later) do
    start = Map.new(before, &{{&1.type, &1.id}, &1.counters})

    later
    |> Enum.group_by(& &1.type)
    |> Map.new(fn {type, threads} ->
      deltas =
        for %{id: id, counters: c} <- threads do
          old = Map.get(start, {type, id}, %{})
          Map.new(c, fn {state, v} -> {state, v - Map.get(old, state, 0)} end)
        end

      {type,
       {length(threads), Enum.reduce(deltas, %{}, &Map.merge(&2, &1, fn _k, a, b -> a + b end))}}
    end)
  end

  # The share of time not asleep, and how that time split between states.
  defp msacc_shares(threads, sums) do
    total = sums |> Map.values() |> Enum.sum()
    awake = total - Map.get(sums, :sleep, 0)
    work = sums |> Map.delete(:sleep) |> Map.new(fn {state, v} -> {state, ratio(v, awake)} end)
    %{threads: threads, busy: ratio(awake, total), work: work}
  end

  # Garbage collection's share of the work of the normal and dirty CPU
  # schedulers, where large heaps are collected, and the schedulers' worth
  # of time it took: a type's gc time over one of its threads' time.
  defp gc_share(sums) do
    types =
      for type <- [:scheduler, :dirty_cpu_scheduler],
          {threads, c} <- [sums[type]],
          do: {threads, c}

    gc = types |> Enum.map(fn {_, c} -> Map.get(c, :gc, 0) end) |> Enum.sum()

    awake =
      types
      |> Enum.map(fn {_, c} -> Enum.sum(Map.values(c)) - Map.get(c, :sleep, 0) end)
      |> Enum.sum()

    schedulers =
      types
      |> Enum.map(fn {threads, c} ->
        ratio(Map.get(c, :gc, 0) * threads, Enum.sum(Map.values(c)))
      end)
      |> Enum.sum()

    {ratio(gc, awake), Float.round(schedulers, 2)}
  end

  defp ratio(_part, whole) when whole <= 0, do: 0.0
  defp ratio(part, whole), do: Float.round(part / whole, 3)

  # A per-second rate from two counter readings, when both are known.
  defp put_rate(map, key, from, to) when is_integer(from) and is_integer(to),
    do: Map.put(map, key, round((to - from) * 1000 / @dist_window_ms))

  defp put_rate(map, _key, _from, _to), do: map

  # Where a logger handler writes.
  defp writes(file) when is_binary(file), do: file
  defp writes(:standard_io), do: "the console (standard_io)"
  defp writes(:standard_error), do: "the console (standard_error)"
  defp writes(nil), do: "elsewhere: see the handler's module"
  defp writes(:undefined), do: "elsewhere: see the handler's module"
  defp writes(other), do: Format.inspect(other)

  defp result(check, status, findings, interpretation) do
    %{
      check: check,
      status: status,
      findings: findings,
      interpretation: String.trim(interpretation)
    }
  end

  defp error_result(check, {:error, message}) when is_binary(message),
    do: %{check: check, status: :error, findings: [], interpretation: "check failed: " <> message}

  defp error_result(check, err) do
    %{
      check: check,
      status: :error,
      findings: [],
      interpretation: "check failed: #{Format.inspect(err)}"
    }
  end
end
