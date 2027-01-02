defmodule OtpDebugMcp.Tools do
  @moduledoc """
  MCP tool components. Each tool is a thin schema + dispatch layer; the real
  logic lives in `OtpDebugMcp.Checks`, `OtpDebugMcp.Target`,
  `OtpDebugMcp.Tracer` and `OtpDebugMcp.Snapshot`.
  """

  alias Anubis.Server.Response
  alias OtpDebugMcp.{Format, Target}

  @doc "Encode any term as a JSON tool response (falling back to inspect for non-JSON terms)."
  def json_response(frame, term) do
    text =
      try do
        JSON.encode!(term)
      rescue
        _ -> Format.inspect(term, pretty: true, limit: 200)
      end

    {:reply, Response.text(Response.tool(), text), frame}
  end

  @doc "A number of seconds in words, in its two largest units."
  def duration(seconds) when seconds < 60, do: "#{seconds} s"
  def duration(seconds) when seconds < 3_600, do: "#{div(seconds, 60)} min #{rem(seconds, 60)} s"

  def duration(seconds) when seconds < 86_400,
    do: "#{div(seconds, 3_600)} h #{div(rem(seconds, 3_600), 60)} min"

  def duration(seconds), do: "#{div(seconds, 86_400)} d #{div(rem(seconds, 86_400), 3_600)} h"

  def error_response(frame, {:error, :not_connected}),
    do:
      error_response(frame, "Not connected to a node: call connect first, with the node's name.")

  def error_response(frame, reason) do
    message =
      cond do
        is_binary(reason) -> reason
        is_map(reason) -> JSON.encode!(reason)
        true -> Format.inspect(reason)
      end

    {:reply, Response.error(Response.tool(), message), frame}
  end

  # Pids arrive as "<0.107.0>", as the target and our tools print them
  # (see OtpDebugMcp.Format), which must be parsed on the target, or in
  # our node's form, "#PID<39943.107.0>" or "<39943.107.0>", from an
  # agent that got one elsewhere, which is already valid locally.
  @doc "A process given as a tool argument: a pid as printed, or a registered name."
  def resolve_process("#PID" <> rest), do: resolve_process(rest)

  def resolve_process("<0." <> _ = pid_str) do
    Target.rpc(:erlang, :list_to_pid, [String.to_charlist(pid_str)])
  end

  def resolve_process("<" <> _ = pid_str) do
    {:ok, :erlang.list_to_pid(String.to_charlist(pid_str))}
  rescue
    ArgumentError -> {:error, {:invalid_pid, pid_str}}
  end

  # A name may come quoted, as Erlang prints atoms like 'log-index'.
  def resolve_process("'" <> quoted) do
    case String.split(quoted, "'") do
      [name, ""] -> resolve_process(name)
      _ -> {:error, {:no_such_process, "'" <> quoted}}
    end
  end

  # A name that isn't an atom on the target can't be registered there, and
  # is never sent as one (see Target.existing_atom/1).
  def resolve_process(name) do
    candidates = Enum.uniq([name, if(elixir_name?(name), do: "Elixir." <> name, else: name)])

    Enum.find_value(candidates, {:error, {:no_such_process, name}}, fn candidate ->
      with {:ok, atom} <- Target.existing_atom(candidate),
           {:ok, pid} when is_pid(pid) <- Target.rpc(:erlang, :whereis, [atom]) do
        {:ok, pid}
      else
        _ -> nil
      end
    end)
  end

  @doc "Whether `name` reads as an Elixir module name: capitalized, without its Elixir. prefix."
  def elixir_name?(name), do: name =~ ~r/^[A-Z]/ and not String.starts_with?(name, "Elixir.")

  defmodule Connect do
    @moduledoc "Connect to a running OTP node as a hidden node. Call this first."
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Target, Tools}

    schema do
      field(:node, :string,
        description:
          "Target node name, e.g. myapp@127.0.0.1 or myapp@hostname. Omit to use the " <>
            "server's OTP_DEBUG_MCP_NODE, which otp-debug-docker sets to the node it found"
      )

      field(:cookie, :string,
        description:
          "Erlang cookie. Omit to use the server's OTP_DEBUG_MCP_COOKIE if set, " <>
            "else this machine's ~/.erlang.cookie"
      )
    end

    def perform(params, frame) do
      case Target.node_or_default(params[:node]) do
        nil ->
          Tools.error_response(
            frame,
            "No node given, and the server has no default (OTP_DEBUG_MCP_NODE): pass node, " <>
              "e.g. myapp@127.0.0.1. Ask the user for it if you don't know it."
          )

        node ->
          connect(node, params, frame)
      end
    end

    defp connect(node, params, frame) do
      case Target.connect(node, params[:cookie]) do
        {:ok, %{recon: recon}} ->
          Tools.json_response(
            frame,
            Map.merge(
              %{
                connected: node,
                recon: recon,
                hint: "Run the `diagnose` tool next for a full health check."
              },
              uptime() |> Map.merge(cluster_hint()) |> Map.merge(read_only())
            )
          )

        {:error, reason} ->
          Tools.error_response(frame, "#{node}: #{inspect(reason)}. " <> connect_hints())
      end
    end

    defp read_only do
      if OtpDebugMcp.Approval.read_only?(),
        do: %{
          read_only:
            "This server is read-only (OTP_DEBUG_MCP_READ_ONLY=true): steps that change " <>
              "something on the node are refused, diagnose runs as with quick. Connecting " <>
              "loaded recon if the node lacked it; recon's code runs only when this tool calls it."
        },
        else: %{}
    end

    # How long the node has run: what happened before it started isn't
    # there to see, and a node that started minutes ago was restarted.
    defp uptime do
      case Target.rpc(:erlang, :statistics, [:wall_clock]) do
        {:ok, {ms, _}} when is_integer(ms) ->
          seconds = div(ms, 1000)

          %{uptime_seconds: seconds, uptime: Tools.duration(seconds)}
          |> Map.merge(
            if seconds < 600,
              do: %{
                uptime_note:
                  "The node started less than ten minutes ago: anything seen before that " <>
                    "was on a previous run, and what grows has only just begun to."
              },
              else: %{}
          )

        _ ->
          %{}
      end
    end

    # A node in a cluster: say so, since comparing the members often finds
    # the odd one out faster than diagnosing one.
    defp cluster_hint do
      case Target.rpc(:erlang, :nodes, []) do
        {:ok, [_ | _] = others} ->
          %{
            cluster: %{
              other_nodes: Enum.map(others, &Atom.to_string/1),
              hint: "This node is in a cluster; the cluster tool compares all its nodes."
            }
          }

        _ ->
          %{}
      end
    end

    defp connect_hints do
      """
      Connection failed. Common causes: wrong cookie (check ~/.erlang.cookie \
      on the target host or the release's RELEASE_COOKIE); target not started \
      with a node name (--sname/--name); shortname vs longname mismatch; \
      epmd or the distribution port not reachable; the target uses TLS \
      distribution and this server doesn't, or the other way round (both \
      need -proto_dist inet_tls and an ssl_dist optfile; see \
      docs/production.md).
      """
    end
  end

  defmodule Diagnose do
    @moduledoc """
    Run the full diagnostic battery (message queues, supervisor restarts and
    crash loops, binary leaks, memory and allocator fragmentation,
    process/atom/port limits, ETS, schedulers, CPU hogs) and say what it
    found: conclusions state each problem once, from what several checks
    measured together (a process that can't keep up, how fast its mailbox
    grows, where it is in its code, who fills it, the memory it holds),
    with the next step; findings are the checks that aren't ok, in full,
    worst first; ok names the rest. This should be the FIRST tool called
    after connect.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Checks, Conclusions, Tools}

    schema do
      field(:verbose, :boolean,
        description:
          "Every check in full, the ok ones too, each with its interpretation " <>
            "(much longer; run_check returns one check that way)"
      )

      field(:quick, :boolean,
        description:
          "Only the checks that read the node: no garbage collection of every process " <>
            "(binary_leak), no microstate accounting (scheduler_time), no trace sessions " <>
            "(long_schedules, and who sends to a long mailbox). For a node in trouble"
      )
    end

    def perform(params, frame) do
      started = System.monotonic_time(:millisecond)
      results = Checks.run_all(quick: params[:quick] == true)

      run = %{
        elapsed_ms: System.monotonic_time(:millisecond) - started,
        skipped: if(params[:quick], do: Checks.not_quick(), else: [])
      }

      if params[:verbose] do
        Tools.json_response(
          frame,
          Map.merge(run, %{conclusions: Conclusions.from(results), checks: results})
        )
      else
        Tools.json_response(frame, Map.merge(Conclusions.report(results), run))
      end
    end
  end

  defmodule RunCheck do
    @moduledoc "Run a single named diagnostic check (cheaper than the full battery)."
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Checks, Tools}

    schema do
      field(:check, {:required, :string},
        description:
          "One of: vm_config (the VM's setup against what it runs on: schedulers against " <>
            "the container's CPU quota, memory against its limit, limits in use, costly " <>
            "settings), message_queues, call_chains (1s: deadlocks, chains of calls, processes " <>
            "many wait on), supervisor_restarts, binary_leak (force-GCs every " <>
            "process), memory_breakdown, " <>
            "allocator_fragmentation, process_count, atom_table, ets_tables, ports, " <>
            "native_memory, native_code, stale_code (old code still running after a hot " <>
            "load, modules unlike their .beam on the code path), logs (where the node's " <>
            "logs go, and whether a file keeps them), distribution (1s: connections to " <>
            "other nodes, their traffic and bytes waiting), schedulers (normal and dirty), " <>
            "long_schedules (2s: native code holding a scheduler, long GCs, busy ports), " <>
            "socket_traffic (1s: the sockets moving the most bytes), top_reductions, " <>
            "scheduler_time (2s: where scheduler time goes: Erlang code, " <>
            "garbage collection, ports, I/O polling, busy-waiting)"
      )
    end

    def perform(%{check: check}, frame) do
      case Enum.find(Checks.all_checks(), &(Atom.to_string(&1) == check)) do
        nil -> Tools.error_response(frame, {:unknown_check, check, Checks.all_checks()})
        name -> Tools.json_response(frame, Checks.run(name))
      end
    end
  end

  defmodule ProcessInfo do
    @moduledoc """
    Deep-inspect one process: process_info, current stacktrace, an estimate
    of its age, the restart history of its supervisor, and (for gen_*
    processes) its state via sys:get_state with a short timeout.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Checks, ProcessContext, Target, Tools}

    schema do
      field(:pid, {:required, :string},
        description:
          "Pid as printed, e.g. <0.123.0>, or a registered name, e.g. MyApp.Worker, " <>
            "my_server or 'my-server'"
      )

      field(:include_state, :boolean,
        description:
          "Also fetch sys:get_state (safe for gen_server/gen_statem; " <>
            "skipped automatically if the process doesn't respond in 2s)"
      )
    end

    def perform(%{pid: pid_str} = params, frame) do
      # Context first: its age estimate counts the processes spawned since,
      # and every rpc spawns one on the target.
      with {:ok, pid} <- Tools.resolve_process(pid_str),
           {:ok, context} <- context(pid),
           {:ok, info} <- Target.rpc(:recon, :info, [pid]) do
        {state, state_summary} =
          cond do
            !params[:include_state] ->
              {"not requested: set include_state to fetch it", nil}

            not sys_safe?(pid) ->
              {"skipped: the process isn't waiting in the loop of an OTP behaviour " <>
                 "(gen_server, gen_statem, gen_event) or a Gleam actor, so it may not " <>
                 "understand sys:get_state, and asking could crash it", nil}

            true ->
              fetch_state(pid)
          end

        binary_bytes =
          case Target.rpc(:recon, :info, [pid, :binary_memory]) do
            {:ok, {:binary_memory, bytes}} -> bytes
            _ -> nil
          end

        Tools.json_response(
          frame,
          context
          |> Map.merge(%{
            pid: Format.inspect(pid),
            info: Format.inspect(info, limit: :infinity, pretty: true),
            binary_memory_bytes: binary_bytes,
            state: state
          })
          |> Map.merge(if pid_str =~ ~r/^[^<#]/, do: %{name: pid_str}, else: %{})
          |> Map.merge(if state_summary, do: %{state_summary: state_summary}, else: %{})
        )
      else
        err -> Tools.error_response(frame, err)
      end
    end

    defp sys_safe?(pid) do
      code = Checks.sys_safe_fun() <> "SysSafe(Pid)."
      Checks.remote_eval(code, Pid: pid) == {:ok, true}
    end

    defp fetch_state(pid) do
      case Target.rpc(:sys, :get_state, [pid, 2_000], 3_000) do
        {:ok, s} ->
          {Format.inspect(s, limit: 100, pretty: true), summarize(s)}

        {:error, {:badrpc, {:EXIT, {:timeout, _}}}} ->
          {"unavailable: the process did not answer sys:get_state within 2s. " <>
             "This is a symptom, not a tool failure: the process is blocked " <>
             "or its mailbox is backed up, so system messages wait in line too.", nil}

        {:error, e} ->
          {"unavailable: #{Format.inspect(e)}", nil}
      end
    end

    # The state's shape and size, which a printout cut off at a depth hides.
    defp summarize(state) do
      kind =
        cond do
          is_list(state) -> %{kind: "list", length: length(state)}
          is_map(state) -> %{kind: "map", size: map_size(state)}
          is_tuple(state) -> %{kind: "tuple", size: tuple_size(state)}
          is_binary(state) -> %{kind: "binary", bytes: byte_size(state)}
          true -> %{kind: "other"}
        end

      Map.put(kind, :words, :erts_debug.flat_size(state))
    end

    # A process that exited is reported by recon:info right after.
    defp context(pid) do
      case ProcessContext.describe(pid) do
        {:ok, context} -> {:ok, context}
        {:error, reason} -> {:ok, %{age: "unavailable: #{Format.inspect(reason)}"}}
      end
    end
  end

  defmodule RecentErrors do
    @moduledoc """
    The errors the node logs: crashes (with who crashed, the reason and the
    stack), supervisor reports, and error and warning messages, grouped by
    who failed and why, counted, with an example of each. Listens for
    duration_ms; with watch_minutes it keeps listening in the background
    instead, and later calls return what it caught. Also reads the newest
    error entries of the node's log files, and of RingLogger's in-memory
    buffer on a node that logs there (Nerves devices do), which hold what
    was logged before. Listening adds a logger handler to the node, removed when the
    window or watch ends; nothing is loaded there.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Errors, Tools}

    schema do
      field(:duration_ms, :integer, description: "How long to listen (default 10000, max 60000)")

      field(:watch_minutes, :integer,
        description:
          "Instead of waiting: keep listening in the background for this long (max 240); " <>
            "call recent_errors again to see what it caught"
      )

      field(:stop, :boolean, description: "Return what the background watch caught and end it")

      field(:level, :string,
        description: "Lowest level to collect: error or warning (default), or any logger level"
      )
    end

    def perform(params, frame) do
      with {:ok, level} <- level(params[:level]),
           {:ok, result} <- run(params, level) do
        ring = ring_logger(level)

        Tools.json_response(
          frame,
          result |> Map.merge(log_files(level, ring)) |> Map.merge(ring)
        )
      else
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end

    defp run(%{stop: true}, _level) do
      case Errors.read(true) do
        {:ok, report} -> {:ok, summary(report, %{watch: Errors.window(report), stopped: true})}
        :none -> {:error, "no watch is running on this node"}
        err -> err
      end
    end

    defp run(%{watch_minutes: minutes}, level) when is_integer(minutes) do
      minutes = minutes |> min(240) |> max(1)

      case Errors.start(level, minutes * 60_000) do
        {:ok, :started} ->
          {:ok,
           %{
             watching: "#{level} and above, for #{minutes} min",
             hint:
               "Call recent_errors again (no arguments) to see what it caught so far, " <>
                 "or with stop: true to end it."
           }}

        {:ok, :already_running} ->
          with {:ok, report} <- Errors.read(false) do
            {:ok,
             summary(report, %{
               watch: Errors.window(report),
               note: "a watch was already running; this is what it caught so far"
             })}
          end

        err ->
          err
      end
    end

    defp run(params, level) do
      duration = (params[:duration_ms] || 10_000) |> min(60_000) |> max(100)

      case Errors.listen(level, duration) do
        {:ok, :window, report} ->
          {:ok, summary(report, %{listened_ms: duration, level: level})}

        {:ok, :watch, report} ->
          {:ok,
           summary(report, %{
             watch: Errors.window(report),
             note: "a background watch is running, so this is what it caught so far"
           })}

        err ->
          err
      end
    end

    defp summary(report, about) do
      about
      |> Map.merge(Errors.summarize(report))
      |> Map.merge(hidden_levels(report))
      |> Map.put(:interpretation, interpretation())
    end

    # Events below the node's primary level are never logged at all.
    defp hidden_levels(%{primary_level: primary, level: level}) do
      if level in Errors.levels() and primary in Errors.levels() and
           Enum.find_index(Errors.levels(), &(&1 == primary)) <
             Enum.find_index(Errors.levels(), &(&1 == level)) do
        %{
          warning:
            "the node's primary logger level is #{primary}, so nothing below it is " <>
              "logged at all, or seen here"
        }
      else
        %{}
      end
    end

    defp hidden_levels(_), do: %{}

    defp log_files(level, ring) do
      case Errors.log_files(level) do
        {:ok, []} when is_map_key(ring, :ring_logger) ->
          %{log_files: "none found: the node logs to RingLogger, in memory (see ring_logger)"}

        {:ok, []} ->
          %{log_files: "none found: the node logs to its console only, or elsewhere"}

        {:ok, files} ->
          %{log_files: files}

        {:error, reason} ->
          %{log_files: "unreadable: #{OtpDebugMcp.Format.inspect(reason)}"}
      end
    end

    # Nerves devices keep their logs in RingLogger's buffer, not in a file.
    defp ring_logger(level) do
      case Errors.ring_logger(level) do
        {:ok, :none} -> %{}
        {:ok, ring} -> %{ring_logger: ring}
        {:error, reason} -> %{ring_logger: "unreadable: #{OtpDebugMcp.Format.inspect(reason)}"}
      end
    end

    defp interpretation do
      """
      groups are the events caught while listening, worst level first, then \
      the most frequent. A crash group is one process (who) failing for one \
      reason, however often: reports counts the reports it caused, since one \
      crash can log several (the behaviour's own, a crash report, and the \
      supervisor's; Elixir nodes drop the last two unless handle_sasl_reports \
      is set). processes is how many different processes it was: one, \
      restarted and failing again, is a crash loop. stack is where it failed, \
      innermost first, and called_with the arguments of a function_clause. \
      A log group is one message logged from one place. log_files holds the \
      newest error entries of the node's log files, from before listening \
      started; entries are told apart by their format, so check the text. \
      ring_logger, on a node that logs to RingLogger (Nerves devices do), \
      holds the newest error entries of its in-memory buffer, also from \
      before listening, grouped the same way, with when the first and the \
      latest were logged (the node's clock); a reboot empties the buffer \
      unless persist_path is set. \
      deadlocks are processes that crashed within 2 s of each other, each \
      while calling the next in a cycle (was_calling, with its request): \
      they waited on each other until a call timed out, and the others' \
      calls ended with it. run_check call_chains sees a deadlock only while \
      it lasts; this finds it afterwards. For one, module_code on each \
      one's callback for the call it makes; the fix is a cast, or a reply \
      from another process, instead of calling back. \
      Next step: module_code with at: file:line for a frame of the stack, \
      and trace_calls on that function to see the calls that fail.\
      """
    end

    defp level(nil), do: {:ok, :warning}

    defp level(name) do
      case Enum.find(Errors.levels(), &(Atom.to_string(&1) == String.downcase(name))) do
        nil -> {:error, "level must be one of: #{Enum.join(Errors.levels(), ", ")}"}
        level -> {:ok, level}
      end
    end
  end

  defmodule Telemetry do
    @moduledoc """
    What the node's telemetry events say over a window: Phoenix requests
    by route, Ecto queries by table and query (with time waiting for a
    pool connection), Oban jobs by worker, HTTP client requests, each with
    its count, durations (p50, p95, max) and slowest example, and the
    errors of exception events. Far cheaper than tracing, and it sees what
    the libraries measure. Without events, it listens to those the node's
    own handlers listen to and the known events of its loaded libraries;
    with list: true it only says which those are. Attaches a handler for
    the window, detached afterwards; nothing is loaded on the node.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:events, {:list, :string},
        description:
          "Events to listen to, e.g. phoenix.router_dispatch.stop or my_app.repo.query; " <>
            "default: those found on the node"
      )

      field(:duration_ms, :integer, description: "How long to listen (default 10000, max 60000)")

      field(:list, :boolean, description: "Only list the events found on the node")
    end

    def perform(%{list: true}, frame) do
      case OtpDebugMcp.Telemetry.discover() do
        {:ok, events} ->
          Tools.json_response(
            frame,
            %{
              events:
                for(
                  {event, source} <- events,
                  do: %{event: OtpDebugMcp.Telemetry.event_name(event), from: source}
                ),
              hint:
                "from: handlers means a handler on the node listens to it; otherwise it's a " <>
                  "known event of a library loaded there. Call telemetry without list to listen."
            }
            |> no_handlers(events)
          )

        {:error, reason} ->
          Tools.error_response(frame, reason)
      end
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 10_000) |> min(60_000) |> max(100)

      case OtpDebugMcp.Telemetry.listen(params[:events], duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end

    # No handler attached to anything: telemetry may have detached one.
    defp no_handlers(response, events) do
      if Enum.any?(events, fn {_, source} -> source == :handlers end) do
        response
      else
        Map.put(
          response,
          :no_handlers,
          "No handler is attached to any event on this node. If metrics or logs " <>
            "built on telemetry went quiet, a handler that raised was detached: " <>
            "telemetry does that on the first exception, logging \"Handler ... has " <>
            "failed and has been detached\" once, at error level (recent_errors " <>
            "finds it in log files). Listening shows whether the events still happen."
        )
      end
    end
  end

  defmodule EtsTable do
    @moduledoc """
    What's in one ETS table: its type, protection, owner and heir, row
    count and memory, its first rows, and a bounded scan of its rows (the
    average row size, the largest rows, and for a bag the keys with the
    most rows). The ets_tables check (in diagnose) names the largest
    tables. Rows are read in chunks and a large row is shown by its key
    and size, so a big table is never copied whole. A private table can
    only be read by its owner: then only its settings are shown.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Ets, Tools}

    schema do
      field(:table, {:required, :string},
        description:
          "The table's name, as the ets_tables check prints it, e.g. sessions or MyApp.Cache"
      )

      field(:rows, :integer, description: "First rows to show (default 10, max 50)")

      field(:scan, :integer,
        description: "Rows to read for sizes and repeated keys (default 10000, max 100000)"
      )
    end

    def perform(%{table: table} = params, frame) do
      rows = (params[:rows] || 10) |> min(50) |> max(0)
      scan = (params[:scan] || 10_000) |> min(100_000) |> max(1)

      case Ets.inspect(table, rows, scan) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule Bandit do
    @moduledoc """
    The node's Bandit web servers (Thousand Island underneath): for each,
    where it listens, its connection limit and how full it is (in total
    and per acceptor), its timeouts, and its connections now: idle
    keep-alives, reading or sending, or handling a request, the busy ones
    grouped by where they wait (a slow upstream, a pool). Then, over a
    window, its telemetry: requests per second by status, the slowest
    routes, failed requests and exceptions, socket errors by reason, and
    connections refused because the limit was reached, which Thousand
    Island doesn't log. Findings come first, worst first.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer, description: "How long to listen (default 5000, max 30000)")
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(30_000) |> max(500)

      case OtpDebugMcp.Bandit.report(duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule Cowboy do
    @moduledoc """
    The node's Cowboy web servers (Ranch listeners underneath): for each,
    where it listens, its connection limit and how full it is (Ranch caps
    each connection supervisor, not the listener), acceptors blocked
    waiting for room, which leaves new clients unaccepted and logs
    nothing, idle and WebSocket connections, the requests in flight
    grouped by where they wait (each runs in a process of its own), those
    still running at the end of the window, its timeouts and routes. Then,
    over the window, Ranch's accept and close rates and, with
    cowboy_telemetry, requests per second by status, the slowest routes,
    handler crashes and early errors. Findings come first, worst first.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer, description: "How long to listen (default 5000, max 30000)")
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(30_000) |> max(500)

      case OtpDebugMcp.Cowboy.report(duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule Yaws do
    @moduledoc """
    The node's Yaws web servers: for each address and port, its virtual
    servers and appmods, its connections against max_connections (past
    which Yaws closes new connections at once), what its acceptor
    processes are doing (accepting, pooled, waiting for a keep-alive
    request, handling one, which runs out/1), the requests in flight
    grouped by where they wait and those still running at the end of the
    window; and the cookie sessions in its ETS table: how many, how fast
    they grow, how many were never used again (a session per request),
    and expired ones still kept until the hourly sweep. Findings come
    first, worst first. Read-only.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer,
        description: "How long between the two samples (default 3000, max 30000)"
      )
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 3_000) |> min(30_000) |> max(500)

      case OtpDebugMcp.Yaws.report(duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule Postgrex do
    @moduledoc """
    The node's Postgrex connection pools (Ecto's Postgres repos among
    them), sampled at the start and the end of a window: each pool's
    connections up or reconnecting, idle or checked out; who holds each
    checked-out one, where in their code, and whether in a transaction
    while doing something else; the callers waiting for a connection,
    how long and from where. With server: true, also the server's side,
    through a short-lived connection of the pool's own options:
    pg_stat_activity for the database, backends idle in a transaction,
    and queries waiting for a lock another backend holds, matched to the
    pool's connections and callers. Findings come first, worst first.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer,
        description: "How long between the two samples (default 3000, max 30000)"
      )

      field(:server, :boolean,
        description:
          "Also read pg_stat_activity and lock waits on the server, through a connection of its own opened with the pool's options (closed after)"
      )
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 3_000) |> min(30_000) |> max(500)

      case OtpDebugMcp.Postgrex.report(duration, server: params[:server] == true) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule Mnesia do
    @moduledoc """
    Mnesia on the node, sampled at the start and the end of a window: its
    db nodes and which run; its tables, largest first, with storage, size,
    memory, where their copies are and whether any is reachable; the
    records transactions wait for a lock on, with who holds the lock and
    where in your code that transaction is; transactions running through
    the window; commits, aborts and restarts a second; its own processes'
    mailboxes; and the system events it reports meanwhile (overload, a
    partition, a node down). Findings come first, worst first.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer,
        description: "How long between the two samples (default 5000, max 30000)"
      )
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(30_000) |> max(500)

      case OtpDebugMcp.Mnesia.report(duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule TelemetryHandlers do
    @moduledoc """
    The telemetry handlers attached on the node, and what they cost: each
    handler's events and function, and whether that function exists (if
    not, it's detached on its first event); handlers that raised in the
    window, which telemetry detached for good, so what they reported has
    stopped; how many processes are inside each handler at a time, and
    about how long it takes per event (a handler runs in the process that
    emits the event, so a slow one slows every emitter), from sampling
    stacks, without tracing; one function attached twice to an event; and
    handlers attached per process or request, piling up. Findings come
    first, worst first.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer, description: "How long to watch (default 5000, max 10000)")
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(10_000) |> max(1_000)

      case OtpDebugMcp.TelemetryHandlers.report(duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule Shackle do
    @moduledoc """
    The node's shackle client pools (and the clients built on shackle:
    marina, anchor, buoy...): for each, its client module and backend,
    pool size, strategy, backlog size and retries, each connection up or
    reconnecting with its requests in flight, and the processes waiting
    for a reply grouped by where they called from. Then, over the window,
    shackle's telemetry by client: replies and their times, timeouts,
    calls refused ({error, no_server}: their connections full or down)
    and late replies. One
    connection backed up while the others aren't is a slow request
    holding up those behind it. Findings come first, worst first.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer, description: "How long to listen (default 5000, max 30000)")
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(30_000) |> max(500)

      case OtpDebugMcp.Shackle.report(duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule RiakCore do
    @moduledoc """
    A riak_core cluster (Riak KV, riak_core_lite, and systems built on
    them) as the connected node sees it: members, their status and whether
    this node reaches them, the claimant, partition ownership and the
    ownership changes awaiting handoff, this node's vnodes (primaries,
    fallbacks held for unreachable owners, and the longest mailboxes, of
    vnodes and their proxies), handoffs running, the services up on each
    member, and riak_core's own cluster-wide ringready and transfers.
    With crdts: true, also the riak_dt sets and maps this node's vnodes
    hold: the largest, those with more actors than the ring has
    partitions, and deferred removes. Findings come first, worst first.
    Changes nothing; crdts: true asks each vnode for its state.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:crdts, :boolean,
        description:
          "Also measure the riak_dt CRDTs (sets, maps) this node's vnodes hold: size, actors, deferred removes. Asks each vnode for its state (sys:get_state); a busy vnode is skipped after 2 s"
      )
    end

    def perform(params, frame) do
      case OtpDebugMcp.RiakCore.report(crdts: params[:crdts] == true) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule CrashDump do
    @moduledoc """
    Why a node died, from its crash dump (erl_crash.dump, or where
    ERL_CRASH_DUMP pointed): what the VM said (the slogan) and what it
    means, the process that was running, the biggest processes and longest
    mailboxes with their stacks, the first messages of the longest one, and
    memory, ports, ETS and atoms, with what stands out. No connection is
    needed: the dump is read on the machine running this server, so copy it
    there first if the node ran elsewhere. Large dumps take a while.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:path, {:required, :string},
        description:
          "Path of the dump on the machine running this server, e.g. /srv/app/erl_crash.dump"
      )

      field(:process, :string,
        description:
          "Also show this process in full: its pid as the dump prints it, e.g. <0.88.0>"
      )
    end

    def perform(%{path: path} = params, frame) do
      case OtpDebugMcp.CrashDump.analyze(Path.expand(path), process: params[:process]) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule SupervisionTree do
    @moduledoc """
    Render the supervision tree of one application on the target node, with
    each supervisor's strategy and restart history (restarts within its
    max_seconds window, the last restart, and whether it is at its limit).
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Checks, Target, Tools}

    schema do
      field(:app, {:required, :string}, description: "OTP application name, e.g. my_app")

      field(:depth, :integer, description: "Max tree depth (default 5)")
    end

    def perform(%{app: app} = params, frame) do
      depth = params[:depth] || 5

      with {:ok, app_atom} <- app_atom(app),
           {:ok, masters} <- Target.rpc(:application_controller, :get_master, [app_atom]),
           true <- is_pid(masters) || {:error, {:app_not_running, app}},
           {:ok, {root, _app}} <- Target.rpc(:application_master, :get_child, [masters]) do
        Tools.json_response(frame, tree(root, depth))
      else
        err -> Tools.error_response(frame, err)
      end
    end

    # A running application's name is an atom on the target already.
    defp app_atom(app) do
      case Target.existing_atom(app) do
        {:ok, atom} -> {:ok, atom}
        :error -> {:error, {:app_not_running, app}}
      end
    end

    @max_children 50

    defp tree(pid, depth) do
      %{supervisor: Format.inspect(pid)}
      |> Map.merge(Checks.restart_history(pid))
      |> Map.merge(children(pid, depth))
    end

    defp children(_pid, 0), do: %{children: "not expanded: depth limit reached"}

    defp children(pid, depth) do
      case Target.rpc(:supervisor, :which_children, [pid], 3_000) do
        {:ok, children} when is_list(children) ->
          shown =
            for {id, child, type, _mods} <- Enum.take(children, @max_children) do
              base = %{id: Format.inspect(id), pid: Format.inspect(child), type: type}

              if type == :supervisor and is_pid(child) do
                base
                |> Map.merge(Checks.restart_history(child))
                |> Map.merge(children(child, depth - 1))
              else
                base
              end
            end

          result = %{child_count: length(children), children: shown}

          if length(children) > @max_children,
            do: Map.put(result, :note, "only the first #{@max_children} children are listed"),
            else: result

        other ->
          %{children: "unavailable: #{Format.inspect(other)}"}
      end
    end
  end

  defmodule CallLatency do
    @moduledoc """
    How long one gen_server (or Elixir GenServer) makes its callers wait,
    and why, with no telemetry needed: over a window, its calls by
    request, each split into the time it waited in the mailbox and the
    time the server took (p50, p95, max); its casts and other messages by
    kind, with their handling time; the share of the window it was busy;
    who waited longest; calls still unanswered at the end. It traces only
    that process, in its own trace session on OTP 27+; the server's state
    is never copied into a trace message.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:process, {:required, :string},
        description:
          "The gen_server: a pid (<0.123.0>) or registered name (an Erlang atom, or an Elixir module such as MyApp.Cache)"
      )

      field(:duration_ms, :integer, description: "How long to trace (default 5000, max 30000)")

      field(:max_events, :integer,
        description: "Stop after this many trace messages (default 50000, max 200000)"
      )

      field(:force, :boolean,
        description:
          "Older nodes (before OTP 27) only: trace even though something else traces in the legacy session"
      )
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(30_000) |> max(500)
      max_events = (params[:max_events] || 50_000) |> min(200_000) |> max(100)

      case OtpDebugMcp.CallLatency.run(params.process, duration, max_events,
             force: params[:force]
           ) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule TraceCalls do
    @moduledoc """
    Trace calls to a module/function on the target, safely: hard caps on
    event count and duration, and an early stop if calls arrive too fast,
    so this cannot flood a production node.

    With exceptions: true, only the calls that raise (an error, exit or
    throw) are reported, each with its arguments and the exception: how to
    see which calls fail on a busy function, and with what.

    process limits it to the calls one process makes. With process and
    exceptions: true, module can be left out: then every exported function
    and BIF that raises in that process is reported, wherever it is, even
    when the process catches the exception (for 10 s at most, since every
    call on the node is a little slower meanwhile).

    On OTP 27+ targets the trace runs in its own isolated trace session and
    never affects other tracing on the node. On older targets it uses
    recon_trace (or, for exceptions, the legacy trace session) and refuses
    if other tracing is active (e.g. someone's recon_trace session), because
    starting this trace would end it; ask the user before retrying with
    force: true.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Tools, Tracer}

    schema do
      field(:module, :string,
        description:
          "Module, e.g. Elixir.MyApp.Worker or ets; may be omitted only with process " <>
            "and exceptions: true"
      )

      field(:function, :string, description: "Function name; omit for all functions")

      field(:process, :string,
        description: "Only the calls this process makes: a pid (<0.123.0>) or registered name"
      )

      field(:max_events, :integer,
        description:
          "Stop after this many events (default 20, max 100); a call and its " <>
            "return or exception are two events"
      )

      field(:duration_ms, :integer,
        description:
          "Stop after this long regardless (default 10000, max 60000; without a " <>
            "module, default 5000, max 10000)"
      )

      field(:exceptions, :boolean,
        description:
          "Only the calls that raise, each with its arguments and the exception; " <>
            "the calls that return aren't reported"
      )

      field(:force, :boolean,
        description:
          "Pre-OTP 27 targets only: trace even though other tracing is active " <>
            "on the node, ending it. Only with the user's explicit permission."
      )
    end

    @whole_node "every exported function and BIF on the node, for this process's calls " <>
                  "only. An exception raised in a private function shows as the first " <>
                  "exported function it passed through, with that call's arguments."

    def perform(params, frame) do
      whole_node? = params[:module] == nil

      with {:ok, process} <- process(params[:process]),
           {:ok, result} <-
             Tracer.trace(
               params[:module],
               params[:function],
               max_events(params),
               duration(params, whole_node?),
               force: params[:force] == true,
               exceptions: params[:exceptions] == true,
               process: process
             ) do
        result =
          result
          |> Map.reject(fn {_k, v} -> is_nil(v) end)
          |> Map.put(
            :stopped_by,
            stopped_by(result.events, max_events(params), params[:exceptions] == true)
          )
          |> then(&if(whole_node?, do: Map.put(&1, :traced, @whole_node), else: &1))

        Tools.json_response(frame, result)
      else
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end

    defp process(nil), do: {:ok, nil}
    defp process(name), do: Tools.resolve_process(name)

    # Tracing every function slows every call on the node a little.
    defp duration(params, whole_node?) do
      {default, max} = if whole_node?, do: {5_000, 10_000}, else: {10_000, 60_000}
      (params[:duration_ms] || default) |> min(max) |> max(100)
    end

    defp max_events(params), do: (params[:max_events] || 20) |> min(100) |> max(1)

    # The events say which limit ended the trace: a call and its return or
    # exception are two events.
    defp stopped_by(events, max, exceptions?) do
      cond do
        Enum.any?(events, &String.starts_with?(&1, "trace stopped early")) ->
          "overload"

        Enum.any?(events, &(&1 =~ "rate limit tripped")) ->
          "overload"

        length(events) >= max and exceptions? ->
          "max_events (a call and its exception count as two)"

        length(events) >= max ->
          "max_events (a call and its return count as two)"

        true ->
          "duration"
      end
    end
  end

  defmodule Phoenix do
    @moduledoc """
    A Phoenix application, sampled at the start and end of a window, with
    its telemetry between: its endpoints (where they listen, their
    sockets, settings such as code_reloader); its routers, and routes an
    earlier route makes unreachable; its LiveView processes by view (one
    per open page): memory, its growth, mailboxes, what the busy ones are
    doing, and for the biggest, which assigns hold the memory; channels
    by module; PubSub topics by subscribers; and over the window LiveView
    callbacks (mount, handle_params, handle_event), channel messages and
    requests, slowest first. Findings come first, worst first. Read-only
    (a LiveView's assigns are read with sys:get_state, for three
    processes at most).
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer,
        description: "How long between the two samples (default 5000, max 30000)"
      )
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(30_000) |> max(500)

      case OtpDebugMcp.Phoenix.report(duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule Hologram do
    @moduledoc """
    A Hologram application's server side, sampled at the start and end of
    a window: its version, env and processes; the tabs' server-sent event
    streams (one process each), how many, and those behind: broadcasts
    waiting in the mailbox, its growth, and the heap against the cap at
    which Hologram's stream is killed and the tab reconnects; the
    channels most streams bind; the subscription registry's mailbox and
    the commands parked waiting for a stream to attach; Hologram.PubSub's
    topics; sync sessions; and Hologram's named processes that are backed
    up. Findings come first, worst first. Read-only (the subscription
    registry's state is read with sys:get_state, for the parked commands).
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer,
        description: "How long between the two samples (default 5000, max 30000)"
      )
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(30_000) |> max(500)

      case OtpDebugMcp.Hologram.report(duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule Ranch do
    @moduledoc """
    Ranch listeners, whatever protocol they run (HTTP for Cowboy, AMQP
    for RabbitMQ, a protocol of your own), sampled at the start and end
    of a window: limits and connections (per connection supervisor),
    acceptors waiting for room; connection processes grouped by where
    they are and the first frame of the protocol's code; connections that
    did nothing through the window (gone quiet, held open with no
    timeout), stuck in their handshake, or with bytes waiting for a slow
    reader; connections removed from the count; and connection processes
    that crashed, from Ranch's log lines, by reason. For Cowboy's
    requests, use the cowboy tool. Read-only.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer,
        description: "How long between the two samples (default 5000, max 30000)"
      )
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(30_000) |> max(500)

      case OtpDebugMcp.Ranch.report(duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule Rabbitmq do
    @moduledoc """
    RabbitMQ, from a node of its cluster, sampled at the start and end of
    a window: version, cluster members running and down, partitions; its
    resource alarms (memory, disk; while one is set every publisher is
    blocked), with memory and disk against their limits; queues by
    messages (ready, unacknowledged), consumers, memory and growth;
    channels holding the most unacknowledged messages, with their
    prefetch; connections by state, and those in flow control or blocked
    through the window. Findings come first, worst first. Read-only.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer,
        description: "How long between the two samples (default 5000, max 30000)"
      )
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(30_000) |> max(500)

      case OtpDebugMcp.Rabbitmq.report(duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule Ejabberd do
    @moduledoc """
    ejabberd, the XMPP server, from a node of its cluster, sampled at the
    start and the end of a window: version, hosts, database, cluster
    nodes running and down; users online by host; client connections
    (c2s) backed up, with their JID, the stanzas waiting (in p1_server's
    queue on the heap, as the mailbox stays short) and their growth,
    memory, whether the socket's still open, and what the process is
    doing; the users with the most offline messages against their limit
    (past it, new ones bounce); the message archive (mod_mam), on Mnesia
    with how slow its table is; MUC rooms and ejabberd's own processes
    with long mailboxes; server-to-server connections. Findings come
    first, worst first. Read-only.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer,
        description: "How long between the two samples (default 5000, max 30000)"
      )
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(30_000) |> max(500)

      case OtpDebugMcp.Ejabberd.report(duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule Emqx do
    @moduledoc """
    EMQX, the MQTT broker, from a node of its cluster, sampled at the
    start and the end of a window: version, cluster and overload
    protection; EMQX's own active alarms; listeners and how full they
    are; clients, sessions, subscriptions; its counters over the window
    (connects, messages received and delivered, dropped by reason,
    sessions taken over or discarded, authentication failures); clients
    that can't keep up (messages in flight unacknowledged, queues full,
    drops); client ids reconnecting; rules and actions failing or
    disconnected. Findings come first, worst first. Read-only.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer,
        description: "How long between the two samples (default 5000, max 30000)"
      )
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(30_000) |> max(500)

      case OtpDebugMcp.Emqx.report(duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule HotSpots do
    @moduledoc """
    Where the node's CPU goes, by function, without tracing: a sampling
    profiler. It finds the busiest processes, samples their stacks every
    10 ms through the window (and scans for busy short-lived processes),
    and ranks functions by their share of the samples: at the top of the
    stack (own time), anywhere in it (with what they call), and the first
    frame of your code (the place to change), with the hottest stacks,
    the busiest processes, and the share of time collecting garbage.
    Start here to tune a program; then profile the module it points to,
    and benchmark the function.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer, description: "How long to sample (default 5000, max 10000)")
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(10_000) |> max(1_000)

      case OtpDebugMcp.HotSpots.report(duration) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule Benchmark do
    @moduledoc """
    Measure a function on the node, and compare: each function called
    with the same arguments, repeatedly, by fresh processes (concurrency
    of them at once), under each set of spawn options. For each: time per
    call (p50, p95, p99, mean, max), reductions per call, calls a second,
    and whether it returned exactly what the first did. Use it to measure
    a hot function, to compare a rewritten version loaded under another
    module name (load_module), and to try process tuning such as a larger
    min_heap_size. It runs the functions for real: whatever they do (a
    write, a message, a call out), they do.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:functions, {:required, {:list, :string}},
        description:
          "Functions to compare, 1 to 4: mod:fun (Erlang) or Mod.fun (Elixir), each taking the same arguments"
      )

      field(:args, {:required, :string},
        description:
          "An Erlang expression, evaluated once on the node, for the list of arguments, e.g. \"[42]\" or \"[quote:sample_order(3000)]\""
      )

      field(:spawn_options, {:list, :string},
        description:
          "Spawn options to compare, each an Erlang list, e.g. [\"[]\", \"[{min_heap_size, 1000000}]\"] (default: [\"[]\"])"
      )

      field(:duration_ms, :integer,
        description: "How long to call each variant (default 2000; at most 12 s in all)"
      )

      field(:concurrency, :integer, description: "Processes calling at once (default 1, max 64)")
      field(:runs, :integer, description: "At most this many calls per process (default 100000)")
    end

    def perform(params, frame) do
      functions = params[:functions] || []

      cond do
        functions == [] or length(functions) > 4 ->
          Tools.error_response(frame, "give 1 to 4 functions")

        true ->
          opts = [
            spawn_options: params[:spawn_options],
            duration_ms: params[:duration_ms] && params[:duration_ms] |> max(100),
            concurrency: params[:concurrency] && params[:concurrency] |> max(1) |> min(64),
            runs: params[:runs] && params[:runs] |> max(1)
          ]

          case OtpDebugMcp.Benchmark.report(functions, params[:args], opts) do
            {:ok, report} -> Tools.json_response(frame, report)
            {:error, reason} -> Tools.error_response(frame, reason)
          end
      end
    end
  end

  defmodule Profile do
    @moduledoc """
    Profile where the time goes, by function: calls, own time and memory
    allocated per function over a short window, from the runtime's
    call_time and call_memory counters (as eprof and tprof use). Give a
    module (and optionally one function), and optionally one process. Run
    it when schedulers are busy or a process is slow, to find which
    functions use the time.

    Counting slows down every profiled call, so keep the scope small on
    production nodes. all_modules profiles every function on the node,
    which is much more expensive: use it only with the user's permission
    there. On OTP 27+ the profile runs in its own isolated trace session and
    never affects other tracing. On older nodes it refuses if other tracing
    is active, because it would end it; ask the user before retrying with
    force: true.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Profiler, Tools}

    schema do
      field(:module, :string,
        description:
          "Module to profile, e.g. Elixir.MyApp.Worker or my_worker; required unless all_modules"
      )

      field(:function, :string, description: "Only this function of the module, every arity")

      field(:process, :string,
        description:
          "Only this process's calls: a pid as printed, e.g. <0.123.0>, or a registered " <>
            "name. Default: every process"
      )

      field(:duration_ms, :integer,
        description: "How long to count (default 5000, max 30000, or 10000 with all_modules)"
      )

      field(:all_modules, :boolean,
        description:
          "Every function of every loaded module, instead of one module. Much more " <>
            "expensive: only with the user's explicit permission on production nodes."
      )

      field(:top, :integer, description: "Functions in each ranking (default 15, max 50)")

      field(:force, :boolean,
        description:
          "Pre-OTP 27 targets only: profile even though other tracing is active on " <>
            "the node, ending it. Only with the user's explicit permission."
      )
    end

    def perform(params, frame) do
      all? = params[:all_modules] == true
      max = if all?, do: 10_000, else: 30_000

      with {:ok, scope} <- scope(params[:module], params[:function], all?),
           {:ok, process} <- process(params[:process]),
           {:ok, result} <-
             Profiler.profile(
               scope,
               (params[:duration_ms] || 5_000) |> min(max) |> max(100),
               process: process,
               top: (params[:top] || 15) |> min(50) |> max(1),
               force: params[:force] == true
             ) do
        Tools.json_response(frame, result)
      else
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end

    defp scope(nil, _function, true), do: {:ok, :all_modules}
    defp scope(nil, _function, false), do: {:error, "give a module, or all_modules: true"}
    defp scope(_module, _function, true), do: {:error, "give a module or all_modules, not both"}
    defp scope(module, function, false), do: {:ok, {:module, module, function}}

    defp process(nil), do: {:ok, nil}
    defp process(name), do: Tools.resolve_process(name)
  end

  defmodule SocketTuning do
    @moduledoc """
    Every TCP and UDP socket on the node, its options and statistics read
    twice a window apart, grouped by what owns them (traffic in and out,
    sends a second, the common value of each option: active, nodelay,
    packet, buffers, watermarks, send_timeout, keepalive), with the
    settings that cost latency or throughput: small writes with Nagle on
    (nodelay false), {active, true} sockets whose owner's mailbox backs
    up, senders blocked past high_watermark (and send_timeout infinity),
    bulk reads through a small buffer, idle connections with keepalive
    off, UDP receive buffers small for their traffic, delay_send.
    Read-only.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:duration_ms, :integer,
        description: "How long between the two samples (default 5000, max 30000)"
      )

      field(:port, :integer, description: "Only sockets with this local or remote port")

      field(:owner, :string,
        description:
          "Only sockets owned by this: a registered name, an initial call as shown in groups, or a pid"
      )
    end

    def perform(params, frame) do
      duration = (params[:duration_ms] || 5_000) |> min(30_000) |> max(500)

      case OtpDebugMcp.SocketTuning.report(duration, port: params[:port], owner: params[:owner]) do
        {:ok, report} -> Tools.json_response(frame, report)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule PortInfo do
    @moduledoc """
    Deep-inspect one port: what it is (a socket, an external program, a
    port driver), its owner and links, bytes in and out, its write queue;
    for a socket its peer and local address, statistics (send_pend: bytes
    waiting to be sent) and options (active mode, packet, buffers,
    watermarks); for an external program its OS pid. The ports check and
    snapshot diffs name ports worth a look.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Ports, Tools}

    schema do
      field(:port, {:required, :string},
        description: "Port as printed, e.g. #Port<0.42>, or a port's registered name"
      )
    end

    def perform(%{port: spec}, frame) do
      with {:ok, port} <- Ports.resolve(spec),
           {:ok, info} <- Ports.info(port) do
        Tools.json_response(frame, info)
      else
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule TracePort do
    @moduledoc """
    Trace one port's traffic (the commands and data its owner sends it,
    and the messages it sends back), or with opened: true the ports opened
    and closed during the window, with who opened them: how to find the
    code leaking sockets or external programs. Capped on events and
    duration, and stopped early if events arrive too fast. On OTP 27+ in
    its own trace session, never affecting other tracing; on older nodes
    it refuses if other tracing is active, because it would end it: ask
    the user before retrying with force: true. Data is truncated.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Ports, Tools}

    schema do
      field(:port, :string,
        description: "Port as printed, e.g. #Port<0.42>, or a registered name"
      )

      field(:opened, :boolean,
        description: "Instead of one port: the ports opened (and closed) during the window"
      )

      field(:max_events, :integer,
        description: "Stop after this many events (default 20, max 100)"
      )

      field(:duration_ms, :integer,
        description: "Stop after this long regardless (default 5000, max 30000)"
      )

      field(:force, :boolean,
        description:
          "Pre-OTP 27 targets only: trace even though other tracing is active on the node, " <>
            "ending it. Only with the user's explicit permission."
      )
    end

    def perform(params, frame) do
      max = (params[:max_events] || 20) |> min(100) |> max(1)
      duration = (params[:duration_ms] || 5_000) |> min(30_000) |> max(100)

      with {:ok, spec} <- spec(params),
           {:ok, result} <- Ports.trace(spec, max, duration, force: params[:force] == true) do
        Tools.json_response(frame, if(spec == :new_ports, do: summarize(result), else: result))
      else
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end

    defp spec(%{opened: true, port: port}) when is_binary(port),
      do: {:error, "give a port, or opened: true, not both"}

    defp spec(%{opened: true}), do: {:ok, :new_ports}
    defp spec(%{port: port}) when is_binary(port), do: Ports.resolve(port)
    defp spec(_), do: {:error, "give a port to trace, or opened: true"}

    # Opened ports by who opened them, named, and what they are, and how
    # many closed again in the window.
    defp summarize(%{events: events} = result) do
      opened =
        for line <- events,
            [_, owner, what] <- [Regex.run(~r/ open (<[\d.]+>) (.+)$/, line)],
            do: {owner, what}

      Map.merge(result, %{
        opened: length(opened),
        closed: Enum.count(events, &(&1 =~ " closed ")),
        opened_by:
          opened
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
          |> Enum.map(fn {owner, whats} ->
            %{owner: owner, ports: length(whats), what: Enum.frequencies(whats)}
            |> Map.merge(owner_name(owner))
          end)
          |> Enum.sort_by(&(-&1.ports))
      })
    end

    defp owner_name(owner) do
      with {:ok, pid} <- Tools.resolve_process(owner),
           %{^pid => fields} <- OtpDebugMcp.Checks.owners([pid]) do
        Map.take(fields, [:owner_name, :owner_initial_call])
      else
        _ -> %{}
      end
    end
  end

  defmodule Cluster do
    @moduledoc """
    Look at every node of the current target's cluster at once: the nodes it
    sees, and the nodes those see (or the nodes given). Actions:

    - compare (default): one row of key metrics per node, the nodes that
      stand out from the others, and partitions (members that don't see
      each other)
    - diagnose: the full diagnose on every node, keeping what isn't ok
    - snapshot_take, then snapshot_diff: which node grows

    Nodes are attached with the current target's cookie. To drill into one
    node, connect to it and use the other tools.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:action, :string,
        description: "compare (default), diagnose, snapshot_take or snapshot_diff"
      )

      field(:nodes, {:list, :string},
        description: "Nodes to include; omit to use the current target's cluster"
      )
    end

    @actions %{
      "compare" => :compare,
      "diagnose" => :diagnose,
      "snapshot_take" => :snapshot_take,
      "snapshot_diff" => :snapshot_diff
    }

    def perform(params, frame) do
      action = params[:action] || "compare"

      with {:ok, fun} <- Map.fetch(@actions, action) |> or_unknown(action),
           {:ok, result} <- apply(OtpDebugMcp.Cluster, fun, [params[:nodes]]) do
        Tools.json_response(frame, result)
      else
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end

    defp or_unknown(:error, action), do: {:error, {:unknown_action, action, Map.keys(@actions)}}
    defp or_unknown(ok, _action), do: ok
  end

  defmodule Snapshot do
    @moduledoc """
    Capture a system snapshot, or diff against the previous one. Growth over
    time (memory, process count, queue lengths, ETS sizes) is far more
    diagnostic than any point-in-time number: take a snapshot, wait, diff.
    Diffs exclude the atoms and code this tool itself adds to the node, and
    forecast when atoms, processes, ports or the container's memory reach
    their limit at the rate they grew.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Snapshotter, Tools}

    schema do
      field(:action, {:required, :string}, description: "\"take\" or \"diff\"")
    end

    def perform(%{action: "take"}, frame) do
      case Snapshotter.take() do
        {:ok, summary} -> Tools.json_response(frame, summary)
        err -> Tools.error_response(frame, err)
      end
    end

    def perform(%{action: "diff"}, frame) do
      case Snapshotter.diff() do
        {:ok, diff} -> Tools.json_response(frame, diff)
        err -> Tools.error_response(frame, err)
      end
    end

    def perform(%{action: other}, frame),
      do: Tools.error_response(frame, {:unknown_action, other})
  end

  defmodule Record do
    @moduledoc """
    Start a flight recorder on the node, so that what it does from now on
    can be read later, by history, even by an agent that connects after an
    incident. Every interval_s it samples memory by category, the process,
    port and atom counts, the five processes with the most memory, the
    longest mailboxes and the most CPU (with their names and where they
    are), and the largest ETS tables; it keeps the last keep_minutes. It
    is a process on the node (nothing is loaded there), runs whether or
    not this tool is connected, stops recording after minutes, keeps what
    it recorded readable for a day more, and is lost if the node restarts.
    It records from when it starts, not before. Called while one runs, it
    says what that one is doing.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Recorder, Tools}

    schema do
      field(:minutes, :integer, description: "How long to record (default 60, max 1440, a day)")

      field(:interval_s, :integer, description: "Seconds between samples (default 10, 2 to 300)")

      field(:keep_minutes, :integer,
        description:
          "How much of the recording to keep, the newest (default 60, max 240); " <>
            "at most minutes"
      )

      field(:stop, :boolean, description: "End the recorder now, and discard what it recorded")
    end

    def perform(%{stop: true}, frame) do
      case Recorder.read(true) do
        {:ok, report} ->
          Tools.json_response(frame, %{stopped: Recorder.status(report)})

        :none ->
          Tools.error_response(frame, "no recorder is running on this node")

        err ->
          Tools.error_response(frame, err)
      end
    end

    def perform(params, frame) do
      minutes = (params[:minutes] || 60) |> min(1440) |> max(1)
      interval_s = (params[:interval_s] || 10) |> min(300) |> max(2)
      keep_minutes = (params[:keep_minutes] || 60) |> min(240) |> max(1) |> min(minutes)
      keep = max(2, div(keep_minutes * 60, interval_s))

      with {:ok, started} <- Recorder.start(minutes * 60_000, interval_s * 1000, keep),
           {:ok, report} <- Recorder.read(false) do
        status = Recorder.status(report)

        Tools.json_response(
          frame,
          case started do
            :started ->
              %{
                started: status,
                hint:
                  "Call history to read it: now, or after an incident. It records from now " <>
                    "on, not before; record with stop: true ends it."
              }

            :already_running ->
              %{
                already_running: status,
                hint:
                  "Only one recorder runs at a time: history reads this one; " <>
                    "record with stop: true ends it, to start another."
              }
          end
        )
      else
        :none -> Tools.error_response(frame, "the recorder stopped as soon as it started")
        err -> Tools.error_response(frame, err)
      end
    end
  end

  defmodule History do
    @moduledoc """
    What the node did while the flight recorder (record) ran, as
    conclusions: what rose or fell (memory by category, processes, ports,
    atoms, run queue) from when to when, which processes' mailboxes and
    memory grew and where they were in their code, which ETS tables grew,
    the busiest process, and when what still grows steadily reaches its
    limit (atoms, processes, ports, the container's memory). Times are the node's clock, in UTC, with how
    long ago. For the hour before an incident, the recorder must have been
    started before it.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Recorder, Tools}

    schema do
      field(:minutes, :integer,
        description: "Only the last this many minutes (default: all kept)"
      )

      field(:raw, :boolean,
        description: "Also the samples themselves, the last 60, summarized (much longer)"
      )
    end

    def perform(params, frame) do
      case Recorder.read(false) do
        {:ok, report} ->
          Tools.json_response(
            frame,
            Recorder.history(report,
              minutes: params[:minutes],
              raw: params[:raw] == true,
              limits: OtpDebugMcp.Forecast.limits()
            )
          )

        :none ->
          Tools.error_response(
            frame,
            "No recorder on this node, so there is no history to read. record starts one: it " <>
              "records from then on, not before. For what happened before, recent_errors reads " <>
              "the node's log files, and crash_dump a dead node's dump."
          )

        err ->
          Tools.error_response(frame, err)
      end
    end
  end

  defmodule WaitForProblem do
    @moduledoc """
    Wait until the flight recorder (record) sees a problem that wasn't there
    when watching began: a series rising or falling past its threshold
    (memory, processes, ports, atoms, run queue), a mailbox past 1,000, a
    process's or an ETS table's memory growing, still so in the latest
    sample. Returns as soon as one appears, or after wait_s with nothing;
    call it again to keep watching. The first call lists what was already
    wrong, which isn't reported as new; each problem is reported once. It
    only reads the recorder's samples, so it needs one running (record).
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Tools, Watch}

    schema do
      field(:wait_s, :integer, description: "How long this call waits (default 50, max 80)")

      field(:restart, :boolean,
        description: "Start watching afresh: what is wrong now becomes known, not new"
      )
    end

    def perform(params, frame) do
      wait_s = (params[:wait_s] || 50) |> min(80) |> max(1)

      case Watch.wait(wait_s * 1000, params[:restart] == true) do
        {:ok, result} ->
          Tools.json_response(frame, result)

        :none ->
          Tools.error_response(
            frame,
            "No recorder on this node: wait_for_problem watches its samples. record starts one."
          )

        err ->
          Tools.error_response(frame, err)
      end
    end
  end

  defmodule RemoteEval do
    @moduledoc """
    Evaluate an Erlang expression on the target node. POWERFUL AND UNSAFE:
    disabled unless the server was started with OTP_DEBUG_MCP_ALLOW_EVAL=true.
    Prefer the purpose-built tools; use this only when they can't answer.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.{Checks, Tools}

    schema do
      field(:code, {:required, :string},
        description: "Erlang expression(s), e.g. \"erlang:statistics(run_queue).\""
      )
    end

    def perform(%{code: code}, frame) do
      if System.get_env("OTP_DEBUG_MCP_ALLOW_EVAL") == "true" do
        case Checks.remote_eval(code) do
          {:ok, value} -> Tools.json_response(frame, %{value: erlang_term(value)})
          {:error, reason} -> Tools.error_response(frame, describe_error(reason))
        end
      else
        Tools.error_response(
          frame,
          "remote_eval is disabled; start the server with OTP_DEBUG_MCP_ALLOW_EVAL=true to enable it"
        )
      end
    end

    # The input is Erlang, so answer in Erlang syntax too (depth-limited).
    defp erlang_term(term), do: Format.erlang(~c"~tP", [term, 40])

    defp describe_error({_loc, mod, desc}) when is_atom(mod),
      do: "syntax error: #{mod.format_error(desc)}"

    defp describe_error({:error, {_loc, mod, desc}, _end_loc}) when is_atom(mod),
      do: "syntax error: #{mod.format_error(desc)}"

    defp describe_error({:badrpc, {:EXIT, {reason, _stack}}}),
      do: "evaluation raised: #{erlang_term(reason)}"

    defp describe_error({:badrpc, :timeout}), do: "evaluation timed out after 15s"
    defp describe_error(other), do: Format.inspect(other)
  end

  defmodule SourceCheck do
    @moduledoc """
    Whether source code on this machine is the version the node runs. Use
    it before reading a cause or writing a fix in the user's checkout,
    and when a stack trace's lines don't fit the source. Give the
    project's directory (or one application's, or one source file); it
    compares every module defined there that the node has loaded: the
    compiled code against the checkout's own builds, and the line each
    function is on, which works without a build and with a stripped
    release. It says which modules and functions differ, the versions of
    the node's applications, and the checkout's commit and uncommitted
    changes. It only reads files; nothing is compiled.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:path, {:required, :string},
        description:
          "The checkout, as an absolute path on the machine this server runs on: a project's directory, or one .ex or .erl file"
      )

      field(:module, :string, description: "Only this module, e.g. MyApp.Worker or my_module")
    end

    def perform(%{path: path} = params, frame) do
      case OtpDebugMcp.SourceCheck.report(path, params[:module]) do
        {:ok, result} -> Tools.json_response(frame, result)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end
  end

  defmodule ModuleCode do
    @moduledoc """
    What a module on the target really contains, including the functions
    macros generated (use GenServer, routers, schemas, DSLs), which its
    source doesn't show. Without function or at: every function with
    where it came from, written in the module or generated by a macro (and
    which macro, and where it was called). With function: that function's
    code as it runs, after macro expansion. With at: which function a
    stack frame's file:line is in, e.g. gen_server.ex:887 from a crash
    report. Generated functions can then be traced and profiled like any
    other.
    """
    use Anubis.Server.Component, type: :tool
    use OtpDebugMcp.Approval

    alias OtpDebugMcp.Tools

    schema do
      field(:module, {:required, :string},
        description: "Module, e.g. Elixir.MyApp.Router, MyApp.Router or my_module"
      )

      field(:function, :string,
        description: "Show this function's code: a name, e.g. handle_call, or name/arity"
      )

      field(:at, :string,
        description: "Find the function a stack frame is in: file:line, e.g. gen_server.ex:887"
      )
    end

    @max_code 20_000

    def perform(%{module: module} = params, frame) do
      with {:ok, info} <- OtpDebugMcp.ModuleCode.fetch(module),
           {:ok, result} <- run(info, params) do
        Tools.json_response(frame, Map.merge(about(info), result))
      else
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end

    defp run(info, %{function: function}) when is_binary(function) do
      with {:ok, rendered} <- OtpDebugMcp.ModuleCode.code(info, function) do
        {:ok,
         %{
           code:
             for r <- rendered do
               f = Enum.find(info.functions, &(OtpDebugMcp.ModuleCode.label(&1) == r.function))

               r
               |> Map.update!(:code, &cap/1)
               |> Map.put(:origin, OtpDebugMcp.ModuleCode.origin(info, f))
             end
         }}
      end
    end

    defp run(info, %{at: at}) when is_binary(at) do
      case Regex.run(~r/^(.+):(\d+)$/, String.trim(at)) do
        [_, file, line] ->
          case OtpDebugMcp.ModuleCode.at(info, file, String.to_integer(line)) do
            [] ->
              {:error, "no function of #{inspect(info.module)} has code at #{at}"}

            functions ->
              {:ok,
               %{
                 at: at,
                 in:
                   for f <- functions do
                     Map.put(OtpDebugMcp.ModuleCode.origin(info, f), :function, label(f))
                   end
               }}
          end

        nil ->
          {:error, "give at as file:line, e.g. gen_server.ex:887"}
      end
    end

    defp run(info, _params) do
      {compiler, functions} =
        Enum.split_with(info.functions, &compiler?(OtpDebugMcp.ModuleCode.origin(info, &1)))

      listed =
        for f <- functions do
          %{function: label(f), exported: f.exported}
          |> Map.merge(OtpDebugMcp.ModuleCode.origin(info, f))
        end

      result = %{
        functions: listed,
        compiler_generated: Enum.map(compiler, &label/1),
        hint:
          "Call module_code with function: to see a function's code, or with at: file:line " <>
            "to find which function a stack frame is in. Generated functions can be traced " <>
            "and profiled like any other."
      }

      {:ok,
       if info.source == nil do
         Map.put(result, :by_file, by_file(info.functions))
       else
         result
       end}
    end

    defp about(info) do
      %{
        module: label_module(info.module),
        beam_file: info.beam_file,
        disassembled:
          case info.disassembled do
            :here ->
              "here"

            :target ->
              "on the node, whose OTP is newer than this server's"

            :no ->
              "couldn't: the node's OTP is newer than this server's and it has no compiler application, so the functions' lines are unknown"
          end,
        loaded: info.loaded,
        source: info.source || "unknown: the .beam was stripped of its compile info",
        debug_info:
          case info.debug_info do
            :elixir ->
              "elixir: the code after macro expansion, with where each function came from"

            :erlang ->
              "erlang: the abstract code"

            :none ->
              "none: the .beam has no debug info (a release strips it by default), so only the " <>
                "line table says where each function's code is from, and code is BEAM assembly. " <>
                "A function " <>
                "defined in another file than the module's own came from a macro. To keep the " <>
                ~s(code, build the release with strip_beams: [keep: ["Dbgi"]].)
          end
      }
    end

    defp compiler?(%{generated_by: "the compiler" <> _}), do: true
    defp compiler?(%{generated_by: "the Elixir compiler"}), do: true
    defp compiler?(_), do: false

    # Functions by the file they're defined in, when the module's own isn't
    # known: the project's file is the module's, a library's is a macro's.
    defp by_file(functions) do
      functions
      |> Enum.reject(&(&1.lines == []))
      |> Enum.group_by(fn %{lines: [{file, _} | _]} -> file end, &label/1)
    end

    defp label(f), do: OtpDebugMcp.ModuleCode.label(f)

    defp label_module(mod) do
      case Atom.to_string(mod) do
        "Elixir." <> elixir -> elixir
        erlang -> erlang
      end
    end

    defp cap(code) when byte_size(code) > @max_code,
      do: binary_part(code, 0, @max_code) <> "\n… (truncated at #{@max_code} bytes)"

    defp cap(code), do: code
  end

  defmodule LoadModule do
    @moduledoc """
    Load a fixed module onto the target, replacing the version it runs, to
    try a fix on the live node; or revert one. The user is asked to approve
    every load, in a dialog from their MCP client: this tool can't load
    anything without that. The node's files aren't changed, so the new code
    lasts until the node restarts. Compile the fix first (mix compile,
    rebar3 compile, erlc) and pass the .beam file.
    """
    use Anubis.Server.Component,
      type: :tool,
      annotations: %{"readOnlyHint" => false, "destructiveHint" => true}

    require Logger

    alias Anubis.Server.{Frame, InputRequired}
    alias OtpDebugMcp.{CodeLoad, Format, Target, Tools, Tracer}

    schema do
      field(:path, :string,
        description:
          "Absolute path of the fixed module's .beam file on the machine running this server, " <>
            "compiled by the target's OTP major version or an older one"
      )

      field(:revert, :string,
        description:
          "Instead of path: a module to reload from the node's own code path, " <>
            "undoing an earlier load, e.g. Elixir.MyApp.Worker or my_worker"
      )
    end

    @impl true
    def execute(params, frame) do
      if OtpDebugMcp.Approval.read_only?() do
        OtpDebugMcp.Audit.not_run("load_module", params, :changes, "refused: read-only mode")

        Tools.error_response(
          frame,
          OtpDebugMcp.Approval.refused("load_module", "it loads new code onto the node.")
        )
      else
        OtpDebugMcp.Audit.call("load_module", params, :changes, fn -> run(params, frame) end)
      end
    end

    defp run(params, frame) do
      with :ok <- can_ask(frame),
           {:ok, target} <- Target.target(),
           {:ok, change} <- change(params),
           {:ok, plan} <- CodeLoad.plan(change.module),
           {:ok, change} <- complete(change, plan) do
        case approval(frame, target, change) do
          :approved -> load(frame, target, change, plan)
          :ask -> ask(frame, target, change, plan)
          {:declined, how} -> Tools.error_response(frame, declined(change, how))
        end
      else
        {:done, result} -> Tools.json_response(frame, result)
        {:error, reason} -> Tools.error_response(frame, reason)
      end
    end

    # The approval is the user's answer to a form the client shows them.
    # Without one there's no way to ask, so no loading.
    defp can_ask(frame) do
      case OtpDebugMcp.Approval.why_client_cannot_ask(frame) do
        nil ->
          :ok

        why ->
          {:error,
           "Nothing was loaded. load_module asks the user to approve each load, in a form the " <>
             "MCP client shows, and this client can't show one: #{why}. Tell the user, and don't " <>
             "retry. To load the fix they can use a client on MCP 2026-07-28 (Claude Code is " <>
             "one), or load it by hand, as without this tool: copy the .beam onto the node's " <>
             "code path and, in a remote shell on the node, run l(Module) (IEx: l Module)."}
      end
    end

    defp change(%{path: path}) when is_binary(path) do
      with {:ok, beam} <- CodeLoad.read_beam(path) do
        {:ok,
         %{module: beam.module, md5: beam.md5, source: {beam.file, beam.binary}, file: beam.file}}
      end
    end

    defp change(%{revert: mod}) when is_binary(mod),
      do: {:ok, %{module: mod |> String.trim("'") |> Tracer.resolve_module(), source: :on_disk}}

    defp change(_), do: {:error, "give either path (a .beam file to load) or revert (a module)"}

    defp complete(%{module: mod}, %{sticky: true}) do
      {:error,
       "#{name(mod)} is one of OTP's own modules (in a sticky directory); " <>
         "this tool doesn't replace those"}
    end

    defp complete(%{source: :on_disk} = change, plan) do
      case plan do
        %{on_disk: :none} ->
          {:error,
           "#{name(change.module)} isn't on the node's code path, so there's no version to revert to"}

        %{on_disk: {_file, md5}, loaded: {_, md5}} ->
          {:done,
           %{
             module: name(change.module),
             unchanged: "the node already runs the version on its code path"
           }}

        %{on_disk: {file, md5}} ->
          {:ok, Map.merge(change, %{md5: md5, file: to_string(file)})}
      end
    end

    defp complete(%{md5: md5} = change, %{loaded: {_, md5}}),
      do:
        {:done,
         %{module: name(change.module), unchanged: "the node already runs this code (same md5)"}}

    defp complete(change, _plan), do: {:ok, change}

    # Approved means the user accepted a form for this very code on this
    # node: the state the form went out with says which, signed and bound
    # to this call's arguments. If the file has changed since, ask again.
    defp approval(frame, target, change) do
      case Frame.input_response(frame, "approve") do
        %{"action" => "accept", "content" => %{"load" => true}} ->
          if Frame.request_state(frame) == {target, change.module, change.md5},
            do: :approved,
            else: :ask

        %{"action" => "accept"} ->
          {:declined, "accepted without ticking the box"}

        %{"action" => action} when action in ["decline", "cancel"] ->
          {:declined, action}

        _ ->
          :ask
      end
    end

    defp ask(frame, target, change, plan) do
      form = %{
        "type" => "object",
        "properties" => %{
          "load" => %{
            "type" => "boolean",
            "title" => if(change.source == :on_disk, do: "Revert it", else: "Load it"),
            "description" => "Every process at once, until the node restarts"
          }
        },
        "required" => ["load"]
      }

      input =
        InputRequired.new()
        |> InputRequired.elicit("approve", question(target, change, plan), form)
        |> InputRequired.state({target, change.module, change.md5})

      {:reply, input, frame}
    end

    # Clients show only the first lines of the message, and may cut long
    # ones short: so the most important facts first, one per line, each
    # md5 before its path.
    defp question(target, change, plan) do
      {verb, label} =
        if change.source == :on_disk,
          do: {"Revert", "Back to"},
          else: {"Load new code for", "New code"}

      now =
        case plan.loaded do
          :not_loaded -> "not loaded on the node"
          {file, md5} -> "md5 #{CodeLoad.hex(md5)}, #{CodeLoad.file_name(file)}"
        end

      running =
        case plan.running do
          {0, _} -> ""
          {1, _} -> "\n1 process is executing it right now."
          {n, _} -> "\n#{n} processes are executing it right now."
        end

      """
      #{verb} #{name(change.module)} on #{target}?
      #{label}: md5 #{CodeLoad.hex(change.md5)}, #{change.file}
      Running now: #{now}#{running}\
      """
    end

    defp load(frame, target, change, plan) do
      case CodeLoad.load(change.module, change.source, change.md5) do
        {:ok, %{file: file, old_code_users: {n, pids}}} ->
          Logger.notice(
            "load_module: approved by the user, loaded #{name(change.module)} " <>
              "(md5 #{CodeLoad.hex(change.md5)}, #{file}) on #{target}"
          )

          Tools.json_response(
            frame,
            %{
              loaded: name(change.module),
              node: target,
              file: file,
              md5: CodeLoad.hex(change.md5),
              replaced: replaced(plan.loaded),
              lasts: lasts(change, plan),
              still_on_old_code: old_code(n, pids),
              hint: "Check the fix: run diagnose, or trace_calls on the fixed function."
            }
            |> Map.reject(fn {_k, v} -> is_nil(v) end)
          )

        {:error, reason} ->
          Tools.error_response(frame, failed(change, reason, plan))
      end
    end

    defp replaced(:not_loaded), do: nil
    defp replaced({file, md5}), do: %{file: CodeLoad.file_name(file), md5: CodeLoad.hex(md5)}

    defp lasts(%{source: :on_disk}, _plan), do: "this is the node's own version again"

    defp lasts(change, %{on_disk: :none}) do
      "until the node restarts: its files aren't changed. The node has no " <>
        "#{name(change.module)} on its code path, so revert can't undo it; a restart does."
    end

    defp lasts(change, _plan) do
      "until the node restarts: its files aren't changed. " <>
        "load_module with revert: #{name(change.module)} undoes it."
    end

    defp old_code(0, _pids), do: nil

    defp old_code(n, pids) do
      %{
        processes: n,
        pids: Enum.map(pids, &Format.inspect/1),
        why:
          "they're in a function of the old version and switch only on their next fully " <>
            "qualified call (Module:function); until then, another load of this module is refused"
      }
    end

    defp declined(change, how) do
      "The user didn't approve (#{how}), so #{name(change.module)} wasn't loaded. " <>
        "Don't ask again unless the user asks for it."
    end

    defp failed(change, {:old_code_in_use, pids}, _plan) do
      "Processes still run code from an earlier load of #{name(change.module)} " <>
        "(#{Enum.map_join(pids, ", ", &Format.inspect/1)}), and loading again would kill them. " <>
        "They switch on their next fully qualified call. Nothing was loaded."
    end

    defp failed(change, :changed, _plan),
      do:
        "#{name(change.module)}'s code changed after the user approved it, so nothing was loaded."

    defp failed(change, :not_on_code_path, _plan),
      do: "#{name(change.module)} is no longer on the node's code path, so nothing was loaded."

    defp failed(_change, :sticky, _plan),
      do: "The module is in a sticky directory, so nothing was loaded."

    defp failed(_change, :badfile, plan) do
      "The node (OTP #{plan.otp_release}) rejected the file, usually because a newer OTP " <>
        "compiled it. Nothing was loaded."
    end

    defp failed(_change, :on_load_failure, _plan),
      do: "The module's -on_load function failed, so the node kept the version it had."

    defp failed(_change, reason, _plan), do: "Loading failed: #{Format.inspect(reason)}"

    defp name(mod) do
      case Atom.to_string(mod) do
        "Elixir." <> elixir -> elixir
        erlang -> erlang
      end
    end
  end
end
