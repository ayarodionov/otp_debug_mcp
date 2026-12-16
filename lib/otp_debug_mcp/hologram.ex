defmodule OtpDebugMcp.Hologram do
  @moduledoc """
  A Hologram application's server side, sampled at the start and the end
  of a window: its version and whether its processes run; the tabs'
  streams (one SSE connection each) with their mailboxes and heaps
  against the cap Hologram puts on them; the channels they bind; the
  subscription registry and the commands parked in it; its PubSub
  topics; the sync sessions; and Hologram's own named processes with
  long mailboxes.

  Hologram runs a page's state in the browser; what runs on the server
  is the page's first render, the commands, and one long-lived process
  per open tab: the HTTP request of its server-sent event stream, which
  writes every broadcast on the channels the tab binds to the client.
  Hologram caps that process's heap (`max_heap_size`, 1,000,000 words,
  killed at the cap) so a client that reads slowly can't grow the node:
  the broadcasts it hasn't written wait in its mailbox, on its heap, and
  at the cap the VM kills it and the tab reconnects. The subscription
  registry is one process, which every stream attaching and every
  command that changes subscriptions calls, one at a time; a command
  whose tab's stream hasn't attached yet is parked there, for a few
  seconds at most.

  The registry's state is read with sys:get_state (half a second at
  most, and not when its mailbox is long), for the number of parked
  commands. Nothing is changed.
  """

  alias OtpDebugMcp.{Checks, Format}

  # Streams and sessions looked at, at most.
  @max_streams 20_000
  @max_sessions 20_000

  @snapshot ~S"""
  Registry = 'Elixir.Hologram.Realtime.SubscriptionRegistry',
  Loaded = case application:get_key(hologram, vsn) of
    {ok, V} -> list_to_binary(V);
    _ -> undefined
  end,
  case Loaded =:= undefined andalso whereis(Registry) =:= undefined of
    true -> not_hologram;
    false ->
      Running = case catch application:which_applications(1000) of
        Apps when is_list(Apps) -> lists:keymember(hologram, 1, Apps);
        _ -> undefined
      end,
      %% Hologram works its env out once, at boot, and keeps it: asked only
      %% of an app that booted.
      Env = case Running of
        true -> case catch 'Elixir.Hologram':env() of E when is_atom(E) -> E; _ -> undefined end;
        _ -> undefined
      end,
      Children = case catch supervisor:which_children('Elixir.Hologram.Supervisor') of
        Cs when is_list(Cs) -> [{Id, is_pid(P)} || {Id, P, _, _} <- Cs];
        _ -> undefined
      end,
      Config = [{K, application:get_env(hologram, K, undefined)}
                || K <- [client_stacktraces, client_error_overlay]],
      Info = fun(P, Keys) -> erlang:process_info(P, Keys) end,
      %% The send_timeout of the socket a stream writes to, over HTTP/1.1
      %% the one its process owns (a port linked to it, with a peer): a
      %% write blocked that long fails, and the connection closes.
      SendTimeout = fun(P) ->
        case erlang:process_info(P, links) of
          {links, Ls} ->
            case [T || L <- Ls, is_port(L),
                       {ok, _} <- [catch inet:peername(L)],
                       {ok, [{send_timeout, T}]} <- [catch inet:getopts(L, [send_timeout])]] of
              [T | _] -> T;
              [] -> undefined
            end;
          _ -> undefined
        end
      end,
      %% A tab's stream: the process of its SSE request, with what it binds.
      Streams = case ets:info(hologram_subscriptions, size) of
        undefined -> undefined;
        Size ->
          Rows = case ets:select(hologram_subscriptions, [{'_', [], ['$_']}], MaxStreams) of
            {Rs, _} -> Rs;
            '$end_of_table' -> []
          end,
          {Size, lists:foldl(
            fun({_Instance, #{sse_pid := P} = E}, Acc) when is_pid(P) ->
                  B = case maps:get(bindings, E, #{}) of M when is_map(M) -> M; _ -> #{} end,
                  Channels = lists:usort([C || {C, _Cid} <- maps:keys(B)]),
                  case Info(P, [memory, message_queue_len, total_heap_size, max_heap_size, current_function, status]) of
                    undefined -> Acc;
                    I0 ->
                      %% Only for one with broadcasts waiting: a port call each.
                      I = case proplists:get_value(message_queue_len, I0) > 10 of
                        true -> I0 ++ [{send_timeout, SendTimeout(P)}];
                        false -> I0
                      end,
                      [{P, not lists:member(maps:get(user_id, E, nil), [nil, undefined]), map_size(B), Channels, I} | Acc]
                  end;
               (_, Acc) -> Acc
            end, [], Rows)}
      end,
      AttachWaitMs = case catch Registry:attach_wait_ms() of W when is_integer(W) -> W; _ -> undefined end,
      RegistryInfo = case whereis(Registry) of
        undefined -> undefined;
        RP ->
          case Info(RP, [message_queue_len, memory]) of
            undefined -> undefined;
            [{message_queue_len, Q}, _] = RI ->
              Parked = case Q < 1000 andalso (catch sys:get_state(RP, 500)) of
                #{waiters := Ws} when is_map(Ws) ->
                  lists:sum([length(L) || L <- maps:values(Ws), is_list(L)]);
                _ -> undefined
              end,
              RI ++ [{parked, Parked}]
          end
      end,
      Table = fun(T) -> case ets:info(T, size) of undefined -> undefined; N -> N end end,
      Tables = [{handshakes, Table(hologram_sse_handshakes)}, {tombstones, Table(hologram_tombstones)}],
      PubSub = case catch 'Elixir.Registry':count('Elixir.Hologram.PubSub') of
        N when is_integer(N), N =< 200000 ->
          Keys = 'Elixir.Registry':select('Elixir.Hologram.PubSub', [{{'$1', '_', '_'}, [], ['$1']}]),
          Counts = lists:foldl(fun(K, A) -> maps:update_with(K, fun(C) -> C + 1 end, 1, A) end, #{}, Keys),
          {N, lists:sublist(lists:reverse(lists:keysort(2, maps:to_list(Counts))), 10)};
        N when is_integer(N) -> {N, []};
        _ -> undefined
      end,
      %% Sync sessions, one per synced tab, each keyed by its own pid.
      Sessions = case catch 'Elixir.Registry':select('Elixir.Hologram.Sync.SessionRegistry',
                                                     [{{'$1', '_', {'$2', '_'}}, [], [{{'$1', '$2'}}]}]) of
        Ss when is_list(Ss) ->
          [{P, U, I} || {P, U} <- lists:sublist(Ss, MaxSessions),
                        I <- [Info(P, [memory, message_queue_len])], I =/= undefined];
        _ -> undefined
      end,
      %% Hologram's own named processes (the dispatcher, the gate, the
      %% registries), each with its mailbox.
      Named = [{N, I} || N <- registered(),
                         lists:prefix("Elixir.Hologram.", atom_to_list(N)),
                         P <- [whereis(N)], is_pid(P),
                         I <- [Info(P, [message_queue_len, memory, current_function])], I =/= undefined],
      LiveReload = is_pid(whereis('Elixir.Hologram.LiveReload')),
      {ok, [{vsn, Loaded}, {running, Running}, {env, Env}, {children, Children},
            {config, Config}, {live_reload, LiveReload}, {attach_wait_ms, AttachWaitMs},
            {word_size, erlang:system_info(wordsize)}],
       Streams, RegistryInfo, Tables, PubSub, Sessions, Named, erlang:monotonic_time(millisecond)}
  end.
  """

  @doc "The Hologram application on the node, sampled `duration_ms` apart."
  def report(duration_ms) do
    with {:ok, first} <- snapshot() do
      case first do
        :not_hologram ->
          {:error,
           "Hologram isn't loaded on this node, and its subscription registry isn't running"}

        _ ->
          Process.sleep(duration_ms)

          case snapshot() do
            {:ok, {:ok, _, _, _, _, _, _, _, _} = last} -> {:ok, analyze(first, last)}
            {:ok, :not_hologram} -> {:error, "Hologram stopped during the window"}
            {:error, _} = err -> err
          end
      end
    end
  end

  defp snapshot,
    do: Checks.remote_eval(@snapshot, MaxSessions: @max_sessions, MaxStreams: @max_streams)

  # -- Analysis ------------------------------------------------------------------

  defp analyze(first, last) do
    {:ok, _, streams0, _, _, _, _, _, t0} = first
    {:ok, info, streams, registry, tables, pubsub, sessions, named, t1} = last
    elapsed = max(t1 - t0, 1)
    info = Map.new(info)

    report =
      %{hologram: hologram(info), window_ms: elapsed}
      |> put(:streams, streams(streams0, streams, elapsed, info[:word_size] || 8))
      |> put(:channels, channels(streams))
      |> put(:subscription_registry, registry(registry, info[:attach_wait_ms]))
      |> put(:tables, tables(tables))
      |> put(:pubsub, pubsub(pubsub))
      |> put(:sync_sessions, sessions(sessions))
      |> put(:backed_up_processes, backed_up(named))

    notes = findings(report) |> Enum.sort_by(fn {level, _} -> level_rank(level) end)

    report
    |> Map.put(:status, status(notes))
    |> Map.put(:findings, for({level, text} <- notes, do: "#{level}: #{text}"))
    |> Map.put(:interpretation, interpretation())
  end

  defp hologram(info) do
    stopped =
      case info[:children] do
        cs when is_list(cs) -> for {id, false} <- cs, do: module(id)
        _ -> []
      end

    config = for {k, v} <- info[:config] || [], v != :undefined, into: %{}, do: {k, v}

    %{version: version(info[:vsn])}
    |> put(:application_running, is_boolean(info[:running]) && info[:running])
    |> put(:env, info[:env] not in [nil, :undefined] && info[:env])
    |> put(:children_not_running, stopped != [] && stopped)
    |> put(:live_reload, info[:live_reload] == true)
    |> put(:config, config != %{} && config)
  end

  defp version(v) when is_binary(v), do: v
  defp version(_), do: "unknown: the hologram application isn't loaded"

  # The tabs' streams: how many, who, and the ones behind.
  defp streams(_, :undefined, _, _), do: false

  defp streams(streams0, {size, rows}, elapsed, word_size) do
    before =
      case streams0 do
        {_, rows0} -> Map.new(rows0, fn {pid, _, _, _, i} -> {pid, i} end)
        _ -> %{}
      end

    now = MapSet.new(rows, &elem(&1, 0))

    described =
      for {pid, signed_in, bindings, channels, i} <- rows do
        i0 = before[pid]
        cap = cap(i[:max_heap_size])

        %{
          pid: pid,
          signed_in: signed_in,
          bindings: bindings,
          channels: channels,
          mailbox: i[:message_queue_len],
          memory: i[:memory],
          heap_words: i[:total_heap_size],
          cap_words: cap,
          in: i[:current_function],
          status: i[:status],
          send_timeout: i[:send_timeout],
          mailbox_growth_per_s:
            i0 && round((i[:message_queue_len] - i0[:message_queue_len]) * 1000 / elapsed),
          heap_growth_per_s:
            i0 && round((i[:total_heap_size] - i0[:total_heap_size]) * 1000 / elapsed)
        }
      end

    behind =
      described
      |> Enum.filter(&behind?/1)
      |> Enum.sort_by(&{-cap_fraction(&1), -&1.mailbox})

    closed = Enum.reject(before, fn {pid, _} -> MapSet.member?(now, pid) end)

    # Closed after the first sample found it behind: killed at the cap, most
    # likely, or its tab closed while it was behind.
    closed_behind =
      Enum.count(closed, fn {_, i} ->
        i[:message_queue_len] > 100 or
          cap_fraction(%{cap_words: cap(i[:max_heap_size]), heap_words: i[:total_heap_size]}) >=
            0.5
      end)

    mems = Enum.map(described, & &1.memory)
    cap_words = described |> Enum.map(& &1.cap_words) |> Enum.find(&(&1 > 0))
    signed = Enum.count(described, & &1.signed_in)

    %{
      open: size,
      signed_in: signed,
      anonymous: length(described) - signed,
      opened_in_window: Enum.count(described, &(not Map.has_key?(before, &1.pid))),
      closed_in_window: length(closed),
      memory_bytes: if(mems == [], do: 0, else: Enum.sum(mems)),
      mailbox_max: described |> Enum.map(& &1.mailbox) |> Enum.max(fn -> 0 end)
    }
    |> put(:looked_at, size > length(rows) && length(rows))
    |> put(:heap_cap_words, cap_words)
    |> put(:heap_cap_mb, cap_words && Float.round(cap_words * word_size / 1_000_000, 1))
    |> put(:closed_while_behind, closed_behind > 0 && closed_behind)
    |> put(:behind, behind != [] && length(behind))
    |> put(:most_behind, behind != [] && Enum.map(Enum.take(behind, 3), &stream/1))
  end

  defp behind?(s),
    do:
      s.mailbox > 100 or (s.mailbox > 10 and (s.mailbox_growth_per_s || 0) > 0) or
        cap_fraction(s) >= 0.5

  defp cap(%{size: size}) when is_integer(size), do: size
  defp cap(_), do: 0

  defp cap_fraction(%{cap_words: cap, heap_words: heap}) when cap > 0, do: heap / cap
  defp cap_fraction(_), do: 0.0

  defp stream(s) do
    %{
      process: Format.inspect(s.pid),
      mailbox: s.mailbox,
      heap_words: s.heap_words,
      channels: Enum.map(Enum.take(s.channels, 5), &channel/1),
      in: mfa(s.in),
      status: s.status
    }
    |> put(:mailbox_growth_per_s, s.mailbox_growth_per_s)
    |> put(:heap_of_cap, s.cap_words > 0 && "#{round(cap_fraction(s) * 100)}%")
    |> put(:heap_growth_words_per_s, (s.heap_growth_per_s || 0) > 0 && s.heap_growth_per_s)
    |> put(:seconds_to_cap, seconds_to_cap(s))
    |> put(:send_timeout_ms, send_timeout(s.send_timeout))
  end

  defp send_timeout(ms) when is_integer(ms), do: ms
  defp send_timeout(:infinity), do: "infinity"
  defp send_timeout(_), do: false

  # What a stream waiting in a socket write comes to: its send_timeout ends
  # the write, and the connection, unless the cap ends the stream first.
  defp blocked_note(%{in: "prim_inet:send/4", send_timeout_ms: ms}) when is_integer(ms),
    do:
      "It is blocked writing to its client, and its socket's send_timeout is #{format_ms(ms)}: a write blocked that long fails and the connection closes, losing what was waiting. Blocked, it isn't collected, so it can pass the cap meanwhile"

  defp blocked_note(%{in: "prim_inet:send/4", send_timeout_ms: "infinity"}),
    do:
      "It is blocked writing to its client, and its socket has no send_timeout: blocked, it isn't collected, so it passes the cap, and grows for as long as the client reads nothing"

  defp blocked_note(_),
    do:
      "A stream that isn't running, blocked writing to a client that reads nothing, isn't collected, so it can pass the cap until it runs again or its write times out"

  defp format_ms(ms) when rem(ms, 1000) == 0, do: "#{div(ms, 1000)} s"
  defp format_ms(ms), do: "#{ms} ms"

  # At the rate its heap grew through the window. A heap grows in steps, so
  # this is rough; a stream that read nothing more in the window keeps on.
  defp seconds_to_cap(%{cap_words: cap, heap_words: heap, heap_growth_per_s: g})
       when cap > 0 and heap < cap and is_integer(g) and g > 0,
       do: max(round((cap - heap) / g), 0)

  defp seconds_to_cap(_), do: false

  # The channels with most streams bound to them.
  defp channels(:undefined), do: false

  defp channels({_, rows}) do
    top =
      rows
      |> Enum.flat_map(fn {_, _, _, channels, _} -> channels end)
      |> Enum.frequencies()
      |> Enum.sort_by(fn {_, n} -> -n end)
      |> Enum.take(10)

    top != [] && for({c, n} <- top, do: %{channel: channel(c), streams: n})
  end

  defp registry(:undefined, _), do: false

  defp registry(info, wait) do
    %{mailbox: info[:message_queue_len], memory_bytes: info[:memory]}
    |> put(:parked_commands, is_integer(info[:parked]) && info[:parked])
    |> put(
      :parked_not_read,
      info[:parked] == :undefined && "busy: it didn't answer within 500 ms"
    )
    |> put(:attach_wait_ms, is_integer(wait) && wait)
  end

  defp tables(t) do
    t = for {k, v} <- t, is_integer(v), into: %{}, do: {k, v}
    t != %{} && t
  end

  defp pubsub(:undefined), do: false

  defp pubsub({n, top}) do
    %{subscriptions: n}
    |> put(
      :topics_with_most,
      top != [] && for({t, c} <- top, do: %{topic: topic(t), subscribers: c})
    )
  end

  defp sessions(:undefined), do: false
  defp sessions([]), do: %{open: 0}

  defp sessions(rows) do
    mems = Enum.map(rows, fn {_, _, i} -> i[:memory] end)
    {pid, _, biggest} = Enum.max_by(rows, fn {_, _, i} -> i[:memory] end)
    {busiest, _, b} = Enum.max_by(rows, fn {_, _, i} -> i[:message_queue_len] end)

    %{
      open: length(rows),
      users: rows |> Enum.map(&elem(&1, 1)) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> length(),
      anonymous: Enum.count(rows, &is_nil(elem(&1, 1))),
      memory_bytes: %{total: Enum.sum(mems), max: biggest[:memory]},
      biggest_process: Format.inspect(pid),
      mailbox_max: b[:message_queue_len]
    }
    |> put(:longest_mailbox_process, b[:message_queue_len] > 0 && Format.inspect(busiest))
  end

  defp backed_up(named) do
    list =
      for {name, i} <- named, i[:message_queue_len] > 10 do
        %{
          process: module(name),
          mailbox: i[:message_queue_len],
          memory_bytes: i[:memory],
          in: mfa(i[:current_function])
        }
      end

    list != [] && Enum.sort_by(list, &(-&1.mailbox))
  end

  # -- Findings ------------------------------------------------------------------

  defp findings(r) do
    streams = stream_findings(r[:streams], r[:channels]) ++ closed_findings(r[:streams])

    registry =
      case r[:subscription_registry] do
        %{mailbox: q} when q > 100 ->
          [
            {:warning,
             "Hologram.Realtime.SubscriptionRegistry has #{q} messages waiting: it is one process, which every tab's stream attaching and every command that changes subscriptions calls, one at a time, so they all wait behind it"}
          ]

        _ ->
          []
      end

    parked =
      case r[:subscription_registry] do
        %{parked_commands: n} = reg when n > 0 ->
          [
            {if(n >= 20, do: :warning, else: :info),
             "#{n} commands are parked in the subscription registry, waiting for their tab's stream to attach#{if reg[:attach_wait_ms], do: " (for up to #{reg.attach_wait_ms} ms)", else: ""}: a command that changes subscriptions answers only once the stream is there. A few, while tabs load, is normal; many means streams attach late, or not at all"}
          ]

        _ ->
          []
      end

    processes =
      for p <- r[:backed_up_processes] || [],
          p.mailbox > 100,
          p.process != "Hologram.Realtime.SubscriptionRegistry" do
        {:warning,
         "#{p.process} has #{p.mailbox} messages waiting, in #{p.in}: it can't keep up, and what it handles waits"}
      end

    sessions =
      case r[:sync_sessions] do
        %{mailbox_max: q, longest_mailbox_process: pid} when q > 100 ->
          [
            {:warning,
             "the sync session #{pid} has #{q} messages waiting: it handles its tab's changes one at a time and can't keep up"}
          ]

        _ ->
          []
      end

    holo = r.hologram

    children =
      case holo[:children_not_running] do
        [_ | _] = ids ->
          [{:warning, "Hologram's supervisor has children not running: #{Enum.join(ids, ", ")}"}]

        _ ->
          []
      end

    reload =
      if holo[:live_reload] && holo[:env] not in [:dev, :test],
        do: [
          {:info,
           "Hologram's live reload is running: it watches the source files and recompiles, which is for development"}
        ],
        else: []

    stacktraces =
      if holo[:env] && holo[:env] not in [:dev, :test] &&
           get_in(holo, [:config, :client_stacktraces]) == true,
         do: [
           {:info,
            "client_stacktraces is on in #{holo.env}: errors in the browser carry argument values and source paths, and the bundles are about a third larger"}
         ],
         else: []

    streams ++ registry ++ processes ++ sessions ++ parked ++ children ++ reload ++ stacktraces
  end

  defp stream_findings(%{most_behind: [worst | _], behind: n, open: open} = s, channels) do
    cap = s[:heap_cap_words]
    pct = worst[:heap_of_cap] && String.to_integer(String.trim_trailing(worst.heap_of_cap, "%"))
    soon = worst[:seconds_to_cap]
    past = pct && pct >= 100

    level =
      cond do
        pct && pct >= 50 -> :critical
        soon && soon <= 60 -> :critical
        true -> :warning
      end

    growing =
      if (worst[:mailbox_growth_per_s] || 0) > 0,
        do: ", #{worst.mailbox_growth_per_s} more a second",
        else: ""

    heap =
      cond do
        is_nil(cap) ->
          ""

        past ->
          ", and a heap of #{worst.heap_words} words, #{worst.heap_of_cap} of the #{cap}-word (#{s[:heap_cap_mb]} MB) cap Hologram puts on a stream: past it. The VM checks that cap only when the process garbage-collects, which it does only when it runs, and this one is #{worst.status}: until it runs again nothing stops it growing, and then it is killed and its tab reconnects, losing what was waiting. #{blocked_note(worst)}"

        true ->
          ", and a heap of #{worst.heap_words} words, #{worst.heap_of_cap} of the #{cap}-word (#{s[:heap_cap_mb]} MB) cap Hologram puts on a stream#{if soon, do: ", which at the rate it grew it reaches in about #{soon} s", else: ""}. At the cap the VM kills a stream when it next garbage-collects, and its tab reconnects, losing what was waiting. #{blocked_note(worst)}"
      end

    busiest =
      case channels do
        [_ | _] ->
          "; the channels most streams bind: #{Enum.map_join(Enum.take(channels, 3), ", ", & &1.channel)}"

        _ ->
          ""
      end

    [
      {level,
       "#{n} of #{open} tabs' streams are behind: the worst, #{worst.process}, has #{worst.mailbox} broadcasts waiting#{growing}, in #{worst.in}#{heap}. A stream writes each broadcast on its tab's channels to the client, and keeps in its mailbox those it hasn't written#{busiest}. Next: process_info on #{worst.process}; then broadcast less on those channels, or smaller params, or find why that client reads slowly"}
    ]
  end

  defp stream_findings(_, _), do: []

  defp closed_findings(%{closed_in_window: n} = s) when n > 0 do
    behind = s[:closed_while_behind]

    [
      {if(behind, do: :warning, else: :info),
       "#{plural(n, "tab's stream", "tabs' streams")} closed in the window#{if behind, do: ", #{behind} of them behind when first sampled: killed at the heap cap, or closed by a write to a client that stopped reading, when the write reached its socket's send_timeout; the tab reconnects. recent_errors shows kills at the cap (maximum heap size reached)", else: ": tabs closed or reloaded, or streams killed at the heap cap (recent_errors would show the kills)"}"}
    ]
  end

  defp closed_findings(_), do: []

  defp plural(1, one, _), do: "1 #{one}"
  defp plural(n, _, many), do: "#{n} #{many}"

  defp level_rank(:critical), do: 0
  defp level_rank(:warning), do: 1
  defp level_rank(_), do: 2

  defp status(notes) do
    cond do
      Enum.any?(notes, &(elem(&1, 0) == :critical)) -> :critical
      Enum.any?(notes, &(elem(&1, 0) == :warning)) -> :warning
      true -> :ok
    end
  end

  # A channel as the app names it: :feed, {:room, 42}.
  defp channel(c), do: Format.inspect(c)

  defp topic(t) when is_binary(t), do: t
  defp topic(t), do: Format.inspect(t)

  defp mfa({m, f, a}) when is_atom(m),
    do: "#{module(m)}#{if elixir?(m), do: ".", else: ":"}#{f}/#{a}"

  defp mfa(other), do: Format.inspect(other)

  defp module(m) when is_atom(m),
    do: if(elixir?(m), do: Format.inspect(m), else: Atom.to_string(m))

  defp module(m), do: Format.inspect(m)
  defp elixir?(m), do: is_atom(m) and String.starts_with?(Atom.to_string(m), "Elixir.")

  defp put(map, _key, value) when value in [nil, false], do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp interpretation do
    """
    hologram: its version, whether its application runs, its env (when it
    booted), children of its supervisor not running, live reload, and
    client settings set explicitly. streams: the tabs' server-sent event
    streams, one process each (the stream's HTTP request): how many,
    signed in or anonymous, opened and closed in the window, their
    memory, and those behind (broadcasts waiting in the mailbox, a
    mailbox growing, or a heap at half the cap Hologram sets): their
    mailbox and its growth, heap against the cap, the channels they
    bind, where they are, and for one with broadcasts waiting, its
    socket's send_timeout (a write blocked that long fails and closes
    the connection; Bandit's is 30 s). At the cap the VM kills the
    stream (the log says the maximum heap size was reached:
    recent_errors) and the tab reconnects. channels: the channels most streams bind. subscription_registry:
    its mailbox, and the commands parked waiting for their tab's stream
    to attach, up to attach_wait_ms. tables: handshakes pending and
    tombstones. pubsub: Hologram.PubSub's subscriptions and topics with
    most subscribers (each gets every broadcast). sync_sessions: one per
    synced tab, with memory and mailbox. backed_up_processes: Hologram's
    named processes with more than 10 messages waiting. Next step:
    process_info on a stream or process named; module_code on the code
    that broadcasts on a busy channel (Hologram.Realtime.broadcast_action).
    """
  end
end
