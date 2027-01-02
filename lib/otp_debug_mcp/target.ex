defmodule OtpDebugMcp.Target do
  @moduledoc """
  Manages the connections to target OTP nodes.

  `connect/2` makes a node the current target, which every tool works on.
  `attach/2` connects further nodes, such as the rest of a cluster, without
  changing it, and `on/2` runs code against one of them: every remote call
  made inside it goes to that node instead.

  We start our own node as a *hidden* node (`--hidden`), so connecting never
  changes the target's cluster topology: the target does not gossip our name
  to other nodes, and `Node.list/0` on the target stays clean. This means the
  tool works against any running Erlang/Elixir/Gleam/LFE system with zero code
  changes or added dependencies on the target side.

  At connect time we inject recon's object code into the target
  (`:code.load_binary/3` over rpc), so all recon-based checks run *on the
  target* even though the target never declared recon as a dependency. A
  target on an older OTP release than ours can't load our compiled code, so
  there recon is compiled on the target from its abstract code.

  All remote calls go through `rpc/4`, which enforces a timeout so a stuck
  target can never hang an MCP tool call indefinitely.
  """

  use GenServer
  require Logger

  @rpc_timeout 5_000
  @recon_modules [:recon, :recon_alloc, :recon_lib, :recon_map, :recon_rec, :recon_trace]
  @injected_marker :otp_debug_mcp_injected

  @doc "recon's modules, which connect injects into a node that lacks them."
  def recon_modules, do: @recon_modules
  @spawns :otp_debug_mcp_target_spawns
  # The debugger's own footprint on the target: atoms known to exist there,
  # functions already called there, and what first-time calls added.
  @known_atoms :otp_debug_mcp_known_atoms
  @called :otp_debug_mcp_called
  @footprint :otp_debug_mcp_footprint
  # Each node's language, :elixir or :erlang, for printing its terms.
  @syntax :otp_debug_mcp_syntax
  # Measured calls still running on each node, whose footprint isn't
  # logged yet, and the lock that makes them take turns.
  @in_flight :otp_debug_mcp_in_flight
  @measuring :otp_debug_mcp_measuring

  # The current target, and every connected node's recon status.
  defstruct current: nil, nodes: %{}

  @override {__MODULE__, :node}

  # -- Client API --------------------------------------------------------------

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # Giving up on a host that doesn't answer takes net_setuptime (7 s by
  # default), and loading recon onto a node of an older OTP release
  # compiles it there: both can take longer than a call's default 5 s.
  @connect_timeout 60_000

  @doc """
  The node named, or else the server's default, `OTP_DEBUG_MCP_NODE`; nil
  if there is neither.
  """
  def node_or_default(node) when node in [nil, ""] do
    case System.get_env("OTP_DEBUG_MCP_NODE") do
      "" -> nil
      default -> default
    end
  end

  def node_or_default(node), do: node

  @doc "Connect to `node` (e.g. `:\"myapp@127.0.0.1\"`), using `cookie` if given."
  @spec connect(String.t(), String.t() | nil) :: {:ok, %{recon: map()}} | {:error, term()}
  def connect(node, cookie \\ nil) do
    GenServer.call(__MODULE__, {:connect, node, cookie}, @connect_timeout)
  catch
    :exit, {:timeout, _} ->
      {:error,
       {:connect_timed_out,
        "connecting took more than #{div(@connect_timeout, 1000)} s and may still be " <>
          "going on: try again in a moment"}}
  end

  @doc """
  Connect `node` (an atom) alongside the current target, without changing
  it. Uses `cookie`, or else the current target's. The node must use the
  same name mode (shortnames or longnames) as the current target.
  """
  @spec attach(node(), atom() | nil) :: {:ok, map()} | {:error, term()}
  def attach(node, cookie \\ nil), do: GenServer.call(__MODULE__, {:attach, node, cookie}, 30_000)

  @doc """
  Whether `node` runs Elixir (`:elixir`) or only Erlang (`:erlang`), so its
  terms can be shown in its own syntax; nil if it isn't connected.
  """
  @spec syntax(node() | nil) :: :elixir | :erlang | nil
  def syntax(node) do
    case :ets.lookup(@syntax, node) do
      [{^node, syntax}] -> syntax
      [] -> nil
    end
  end

  @doc "Every connected node, the current target first."
  @spec attached_nodes() :: [node()]
  def attached_nodes, do: GenServer.call(__MODULE__, :attached_nodes)

  @doc """
  Run `fun` with `node` as the target of every call in this process: rpcs,
  checks, snapshots, traces. `node` must be connected or attached.
  """
  def on(node, fun) do
    previous = Process.put(@override, node)

    try do
      fun.()
    after
      if previous, do: Process.put(@override, previous), else: Process.delete(@override)
    end
  end

  @doc """
  The target node: the one given to `on/2`, or else the current target. If
  the connection dropped (e.g. the target restarted), one reconnect is
  attempted, re-injecting recon on success.
  """
  @spec target() :: {:ok, node()} | {:error, :not_connected | {:connection_lost, node()}}
  def target, do: GenServer.call(__MODULE__, {:target, Process.get(@override)})

  @doc "The target node, or nil before the first connect. Never reconnects."
  @spec connected_node() :: node() | nil
  def connected_node,
    do: Process.get(@override) || GenServer.call(__MODULE__, :connected_node)

  @doc """
  Run `mod.fun(args)` on the target node with a bounded timeout.
  Returns `{:ok, result}` or `{:error, reason}`.
  """
  @spec rpc(module(), atom(), [term()], timeout()) :: {:ok, term()} | {:error, term()}
  def rpc(mod, fun, args, timeout \\ @rpc_timeout) do
    case target() do
      {:error, _} = err ->
        err

      {:ok, target} ->
        case with_stderr_group_leader(fn -> call(target, mod, fun, args, timeout) end) do
          {:badrpc, {:EXIT, {:undef, [{m, f, a, _} | _]}}} when m in @recon_modules ->
            {:error, missing_recon_message(m, f, length(a))}

          {:badrpc, reason} ->
            {:error, {:badrpc, reason}}

          result ->
            {:ok, result}
        end
    end
  end

  @doc "Why a recon function is undefined on the target, given how recon got there."
  def missing_recon_message(m, f, arity) do
    case GenServer.call(__MODULE__, {:recon, connected_node()}) do
      %{source: "unavailable", reason: reason} ->
        "#{m}:#{f}/#{arity} is not available: #{reason}"

      %{source: "target"} ->
        "#{m}:#{f}/#{arity} is not available in the target's own recon version, " <>
          "which is used as-is so that its running recon sessions are left " <>
          "untouched. Other checks still work."

      _ ->
        "#{m}:#{f}/#{arity} is not available on the target, although recon was " <>
          "injected. Call connect again to re-inject it."
    end
  end

  @doc """
  Record that we spawned `n` processes on `target`. Each rpc spawns one
  there; `OtpDebugMcp.ProcessContext` discounts them when it estimates a
  process's age from the pids spawned since.
  """
  def note_spawns(target, n \\ 1) do
    now = System.monotonic_time(:microsecond)
    for i <- 1..n//1, do: :ets.insert(@spawns, {{now, i, make_ref()}, target})
    :ok
  end

  @doc """
  How many seconds before monotonic time `at_us` each of our spawns on
  `target` happened, most recent first; spawns up to `slack_us` after it
  count as 0. Forgets spawns older than an hour.
  """
  def own_spawn_ages(target, at_us, slack_us \\ 0) do
    cutoff = at_us - 3_600_000_000
    :ets.select_delete(@spawns, [{{{:"$1", :_, :_}, :_}, [{:<, :"$1", cutoff}], [true]}])

    for {{t, _, _}, ^target} <- :ets.tab2list(@spawns), t <= at_us + slack_us do
      max(at_us - t, 0) / 1_000_000
    end
    |> Enum.sort()
  end

  @doc """
  Run `fun`, which sends `term` to the target, and log what it adds there.

  Atoms are never freed, and sending a term creates its atoms on the
  receiving node; calling a module for the first time may load it. So the
  first time `signature` is used, or when `term` holds atoms we haven't
  sent before, the target's atom count and code memory are read before and
  after, and the difference is logged for `footprint_since/2`, which
  snapshot diffs subtract. Repeat calls cost nothing extra.

  A first call is measured even into a loaded module, since the call may
  load others. Measuring a long call (a 1s sample) counts whatever the node
  itself does meanwhile as this tool's, so measurements of growth, like
  the atom check's, shouldn't overlap one.
  """
  def with_footprint(target, signature, term, fun) do
    new_atoms =
      Enum.reject(atoms_in(term, MapSet.new()), &:ets.member(@known_atoms, {target, &1}))

    first_call? = :ets.insert_new(@called, {{target, signature}})

    # Atoms new to us may still exist there, e.g. function names of loaded
    # modules; only the missing ones would be created.
    missing = Enum.reject(new_atoms, &exists_on?(target, &1))

    measure? = missing != [] or first_call?

    unless measure?, do: for(atom <- new_atoms, do: :ets.insert(@known_atoms, {{target, atom}}))

    if measure? do
      :ets.update_counter(@in_flight, target, 1, {target, 0})
      :ets.update_counter(@in_flight, {:started, target}, 1, {{:started, target}, 0})

      try do
        # One measured call at a time per node: overlapping windows would
        # each count the other's atoms.
        with_measuring_lock(target, fn ->
          before = footprint_reading(target)
          result = fun.()
          for atom <- new_atoms, do: :ets.insert(@known_atoms, {{target, atom}})
          record_footprint(target, before, footprint_reading(target))
          result
        end)
      after
        :ets.update_counter(@in_flight, target, -1, {target, 0})
      end
    else
      fun.()
    end
  end

  # A lock held by this process; a process holding it can measure inside it
  # again (a measured call that makes another).
  defp with_measuring_lock(target, fun) do
    case :ets.lookup(@measuring, target) do
      [{^target, holder}] when holder == self() ->
        fun.()

      _ ->
        acquire(target)

        try do
          fun.()
        after
          :ets.delete_object(@measuring, {target, self()})
        end
    end
  end

  defp acquire(target) do
    unless :ets.insert_new(@measuring, {target, self()}) do
      case :ets.lookup(@measuring, target) do
        # Taken over from a holder that died without letting go.
        [{^target, holder}] ->
          if Process.alive?(holder),
            do: Process.sleep(5),
            else: :ets.delete_object(@measuring, {target, holder})

        [] ->
          :ok
      end

      acquire(target)
    end
  end

  @doc """
  How many measured calls have started on `target` so far: a measurement
  of growth that sees this change during its window overlapped one.
  """
  def measured_calls(target) do
    case :ets.lookup(@in_flight, {:started, target}) do
      [{_, n}] -> n
      [] -> 0
    end
  end

  @doc """
  Wait, up to `timeout` ms, until every measured call on `target` has
  finished and logged its footprint, so `footprint_since/2` covers all this
  tool did there so far. For measurements taken while other calls run.
  """
  def await_footprint(target, timeout \\ 5_000) do
    case :ets.lookup(@in_flight, target) do
      [{^target, n}] when n > 0 and timeout > 0 ->
        Process.sleep(20)
        await_footprint(target, timeout - 20)

      _ ->
        :ok
    end
  end

  @doc """
  What this tool added to `target` since monotonic time `since_us`:
  `%{atoms: count, code_bytes: bytes}`.
  """
  def footprint_since(target, since_us) do
    :ets.select(@footprint, [
      {{{:"$1", :_}, target, :"$2", :"$3"}, [{:>=, :"$1", since_us}], [{{:"$2", :"$3"}}]}
    ])
    |> Enum.reduce(%{atoms: 0, code_bytes: 0}, fn {atoms, code}, acc ->
      %{atoms: acc.atoms + atoms, code_bytes: acc.code_bytes + code}
    end)
  end

  @doc """
  The atom named `name` on the target, if it exists there: for names that
  come from tool arguments. Sending an atom creates it on the receiving
  node, where atoms are never freed, so a mistyped name would stay in the
  target's atom table; this sends a binary, and creates nothing.
  """
  def existing_atom(name) when is_binary(name) do
    case rpc(:erlang, :binary_to_existing_atom, [name, :utf8]) do
      {:ok, atom} when is_atom(atom) -> {:ok, atom}
      _ -> :error
    end
  end

  # Sends a binary, so the check itself creates nothing.
  defp exists_on?(target, atom),
    do: raw_call(target, :erlang, :binary_to_existing_atom, [Atom.to_string(atom), :utf8]) == atom

  defp footprint_reading(target) do
    with atoms when is_integer(atoms) <- raw_call(target, :erlang, :system_info, [:atom_count]),
         code when is_integer(code) <- raw_call(target, :erlang, :memory, [:code]) do
      {atoms, code}
    else
      _ -> nil
    end
  end

  defp record_footprint(target, {atoms0, code0}, {atoms1, code1})
       when atoms1 > atoms0 or code1 > code0 do
    key = {System.monotonic_time(:microsecond), make_ref()}
    :ets.insert(@footprint, {key, target, max(atoms1 - atoms0, 0), max(code1 - code0, 0)})
  end

  defp record_footprint(_target, _, _), do: :ok

  defp atoms_in(atom, acc) when is_atom(atom), do: MapSet.put(acc, atom)
  defp atoms_in([head | tail], acc), do: atoms_in(tail, atoms_in(head, acc))
  defp atoms_in(tuple, acc) when is_tuple(tuple), do: atoms_in(Tuple.to_list(tuple), acc)

  defp atoms_in(map, acc) when is_map(map),
    do: map |> :maps.to_list() |> atoms_in(acc)

  defp atoms_in(_other, acc), do: acc

  # A target that restarted has none of the atoms or code we added.
  defp forget_footprint(target) do
    :ets.match_delete(@known_atoms, {{target, :_}})
    :ets.match_delete(@called, {{target, :_}})
  end

  @doc """
  Run `fun` with this process's group leader set to stderr.

  Remote processes (rpc workers, remote spawns) send their io to the caller's
  group leader. Over MCP stdio, stdout is the protocol stream, so any
  `io:format` on the target must never reach it.
  """
  def with_stderr_group_leader(fun) do
    original = Process.group_leader()
    Process.group_leader(self(), Process.whereis(:standard_error))

    try do
      fun.()
    after
      Process.group_leader(self(), original)
    end
  end

  # -- GenServer ---------------------------------------------------------------

  @impl true
  def init(_opts) do
    :ets.new(@spawns, [:named_table, :public, :ordered_set, write_concurrency: true])

    for table <- [@known_atoms, @called],
        do: :ets.new(table, [:named_table, :public, :set, read_concurrency: true])

    :ets.new(@footprint, [:named_table, :public, :ordered_set])
    :ets.new(@syntax, [:named_table, :public, :set, read_concurrency: true])
    :ets.new(@in_flight, [:named_table, :public, :set, write_concurrency: true])
    :ets.new(@measuring, [:named_table, :public, :set])
    {:ok, %__MODULE__{}}
  end

  @impl true
  def handle_call({:connect, node_str, cookie}, _from, state) do
    target = String.to_atom(node_str)

    # Switching between shortnames and longnames restarts distribution,
    # which drops every connection.
    state = if switches_mode?(target), do: %__MODULE__{}, else: state

    # An existing connection would make Node.connect succeed whatever the
    # cookie, so a wrong cookie would be reported as connected (and break
    # the next reconnect). Start over so the cookie is always checked.
    if target in Node.list(:hidden), do: Node.disconnect(target)
    forget_footprint(target)

    with :ok <- ensure_distribution(target),
         :ok <- set_cookie(target, cookie),
         true <- Node.connect(target) || {:error, :connection_failed} do
      recon = inject_recon(target)
      Logger.info("connected to #{target} (hidden), recon: #{inspect(recon)}")
      state = %{state | current: target, nodes: Map.put(state.nodes, target, recon)}
      {:reply, {:ok, %{recon: recon}}, state}
    else
      {:error, _} = err ->
        # The previous current target stays, unless this was it.
        nodes = Map.delete(state.nodes, target)
        current = if state.current == target, do: nil, else: state.current
        {:reply, err, %{state | current: current, nodes: nodes}}
    end
  end

  def handle_call({:attach, _target, _cookie}, _from, %{current: nil} = state),
    do: {:reply, {:error, :not_connected}, state}

  def handle_call({:attach, target, cookie}, _from, state) do
    cond do
      Map.has_key?(state.nodes, target) and target in Node.list(:hidden) ->
        {:reply, {:ok, state.nodes[target]}, state}

      switches_mode?(target) ->
        {:reply, {:error, {:name_mode_differs, target}}, state}

      true ->
        Node.set_cookie(target, cookie || :erlang.get_cookie(state.current))

        if Node.connect(target) do
          forget_footprint(target)
          recon = inject_recon(target)
          Logger.info("attached #{target} (hidden), recon: #{inspect(recon)}")
          {:reply, {:ok, recon}, %{state | nodes: Map.put(state.nodes, target, recon)}}
        else
          {:reply, {:error, :connection_failed}, state}
        end
    end
  end

  def handle_call(:attached_nodes, _from, state) do
    others = state.nodes |> Map.keys() |> List.delete(state.current) |> Enum.sort()
    {:reply, if(state.current, do: [state.current | others], else: others), state}
  end

  def handle_call({:recon, node}, _from, state), do: {:reply, state.nodes[node], state}
  def handle_call(:connected_node, _from, state), do: {:reply, state.current, state}

  # Before any connect there is no current node: calling this clause again
  # with it would loop until the caller's timeout.
  def handle_call({:target, nil}, _from, %{current: nil} = state),
    do: {:reply, {:error, :not_connected}, state}

  def handle_call({:target, nil}, from, state),
    do: handle_call({:target, state.current}, from, state)

  def handle_call({:target, node}, _from, state) do
    cond do
      not Map.has_key?(state.nodes, node) ->
        {:reply, {:error, :not_connected}, state}

      node in Node.list(:hidden) ->
        {:reply, {:ok, node}, state}

      Node.connect(node) ->
        forget_footprint(node)
        recon = inject_recon(node)
        Logger.info("reconnected to #{node}, recon: #{inspect(recon)}")
        {:reply, {:ok, node}, %{state | nodes: Map.put(state.nodes, node, recon)}}

      true ->
        {:reply, {:error, {:connection_lost, node}}, state}
    end
  end

  defp switches_mode?(target), do: Node.alive?() and current_name_domain() != name_domain(target)

  # -- Internals ---------------------------------------------------------------

  # Distribution is started at connect time because shortnames and longnames
  # nodes cannot talk to each other: the mode must match the target's name.
  # Mix releases default to shortnames (app@host); `--name` / IPs use longnames.
  defp ensure_distribution(target) do
    want = name_domain(target)

    cond do
      Node.alive?() and current_name_domain() == want ->
        :ok

      true ->
        # Switching modes: connect means "debug this target now", so dropping
        # connections made in the other mode is the intended effect.
        if Node.alive?() do
          Enum.each(Node.list(:connected), &Node.disconnect/1)
          :net_kernel.stop()
        end

        start_distribution(target, want)
    end
  end

  defp start_distribution(target, name_domain) do
    # epmd must be running before a node can register itself.
    System.cmd("epmd", ["-daemon"], stderr_to_stdout: true)

    base = "otp_debug_mcp_#{System.pid()}"

    name =
      case {name_domain, host(target)} do
        {:longnames, host} when host in ["127.0.0.1", "localhost"] -> :"#{base}@127.0.0.1"
        _ -> String.to_atom(base)
      end

    case start_net_kernel(name, name_domain, target) do
      {:ok, _} ->
        # Our node's own cookie guards connections to it, which it never
        # needs. It would otherwise be ~/.erlang.cookie or, in a release, the
        # cookie generated at build time, which anyone with a copy of the
        # release has. Each target's cookie is set separately.
        Node.set_cookie(random_cookie())
        :ok

      {:error, reason} ->
        {:error, {:distribution_failed, reason}}
    end
  end

  # A bare long name takes its host from this machine's fully qualified
  # name, which a container or a Kubernetes pod usually lacks: its hostname
  # has no domain. Then name it by the address it reaches the target from.
  # Nothing connects to this node (it doesn't listen), so the name only has
  # to be valid.
  defp start_net_kernel(name, name_domain, target) do
    opts = %{name_domain: name_domain, hidden: true}

    with {:error, _} = error <- :net_kernel.start(name, opts) do
      case {name_domain, own_address(target)} do
        {:longnames, {:ok, address}} ->
          [base | _] = name |> Atom.to_string() |> String.split("@")
          :net_kernel.start(:"#{base}@#{address}", opts)

        _ ->
          error
      end
    end
  end

  # The local address of the route to the target: connecting a UDP socket
  # picks it without sending anything.
  defp own_address(target) do
    with {:ok, ip} <- :inet.getaddr(String.to_charlist(host(target)), :inet),
         {:ok, socket} <- :gen_udp.open(0) do
      address =
        with :ok <- :gen_udp.connect(socket, ip, 4369),
             {:ok, {own, _port}} <- :inet.sockname(socket),
             do: {:ok, own |> :inet.ntoa() |> to_string()}

      :gen_udp.close(socket)
      address
    end
  end

  defp random_cookie,
    do: 24 |> :crypto.strong_rand_bytes() |> Base.encode32(padding: false) |> String.to_atom()

  defp host(target), do: target |> Atom.to_string() |> String.split("@") |> List.last()

  defp name_domain(target) do
    if host(target) =~ ~r/[.:]/, do: :longnames, else: :shortnames
  end

  defp current_name_domain do
    if :net_kernel.longnames(), do: :longnames, else: :shortnames
  end

  # Without an explicit cookie, use OTP_DEBUG_MCP_COOKIE from the server's
  # environment, which keeps a production cookie out of the agent's context,
  # or else ~/.erlang.cookie (what `iex --sname` and `erl -sname` use).
  defp set_cookie(target, nil) do
    case System.get_env("OTP_DEBUG_MCP_COOKIE") do
      cookie when cookie not in [nil, ""] ->
        set_cookie(target, cookie)

      _ ->
        path = Path.join(System.user_home!(), ".erlang.cookie")

        case File.read(path) do
          {:ok, cookie} -> set_cookie(target, String.trim(cookie))
          {:error, _} -> :ok
        end
    end
  end

  defp set_cookie(target, cookie) do
    Node.set_cookie(target, String.to_atom(cookie))
    :ok
  end

  # Push recon's BEAM code into the target so checks can call it remotely,
  # but only modules the target doesn't already have (loaded or on its code
  # path). Loading over an existing module would make the target's version
  # "old", and the next load hard-purges it, killing any process still
  # running it, such as an operator's recon_trace session. This also makes
  # repeat connects and reconnects load nothing.
  defp inject_recon(target) do
    detect_syntax(target)
    _ = Application.load(:recon)

    missing =
      for mod <- Application.spec(:recon, :modules) || [],
          call(target, :code, :which, [mod], @rpc_timeout) == :non_existing,
          do: mod

    case load_recon(target, missing) do
      {:ok, how} -> describe_recon(target, missing, how)
      {:error, reason} -> %{source: "unavailable", reason: reason}
    end
  end

  defp detect_syntax(target) do
    syntax =
      case call(target, :application, :which_applications, [], @rpc_timeout) do
        apps when is_list(apps) ->
          if List.keymember?(apps, :elixir, 0), do: :elixir, else: :erlang

        _ ->
          :elixir
      end

    :ets.insert(@syntax, {target, syntax})
  end

  defp describe_recon(target, injected, how) do
    ours =
      %{source: "injected", version: to_string(Application.spec(:recon, :vsn))}
      |> Map.merge(if how == :compiled, do: %{compiled_on_target: true}, else: %{})

    # A target that depends on recon has the application loaded (releases
    # load every app); our injection loads bare modules only.
    target_app = call(target, :application, :get_key, [:recon, :vsn], @rpc_timeout)

    cond do
      :recon in injected ->
        ours

      match?({:ok, _}, target_app) ->
        {:ok, vsn} = target_app
        %{source: "target", version: to_string(vsn), injected_missing_modules: injected}

      # Present without its application: injected by an earlier connect.
      injected_by_us?(target) ->
        ours

      true ->
        %{source: "target", version: "unknown", injected_missing_modules: injected}
    end
  end

  defp injected_by_us?(target) do
    case call(target, :recon, :module_info, [], @rpc_timeout) do
      info when is_list(info) ->
        info[:md5] == :recon.module_info(:md5) or
          Keyword.has_key?(info[:attributes] || [], @injected_marker)

      _ ->
        false
    end
  end

  # Code compiled by a newer OTP generally can't be loaded by an older one
  # (OTP 28's atom table encoding is unreadable to OTP 26, for one). So for
  # an older target, recon is compiled *there*, from the abstract code in
  # our copy's debug_info, with the target's own compiler. Compiled modules
  # get a marker attribute (@injected_marker) so a later connect recognizes
  # them as ours.

  defp load_recon(_target, []), do: {:ok, :none}

  defp load_recon(target, modules) do
    with {:ok, how} <- load_method(target) do
      Enum.reduce_while(modules, {:ok, how}, fn mod, acc ->
        case load_module(target, mod, how) do
          :ok ->
            {:cont, acc}

          {:error, reason} ->
            {:halt, {:error, "could not load #{mod} into the target: #{reason}"}}
        end
      end)
    end
  end

  defp load_method(target) do
    ours = :erlang.system_info(:otp_release) |> to_string()
    theirs = call(target, :erlang, :system_info, [:otp_release], @rpc_timeout) |> to_string()

    cond do
      otp_major(theirs) >= otp_major(ours) ->
        {:ok, :loaded}

      call(target, :code, :which, [:compile], @rpc_timeout) != :non_existing ->
        {:ok, :compiled}

      true ->
        {:error,
         "the target runs OTP #{theirs}, older than this tool's OTP #{ours}, so recon has " <>
           "to be compiled on the target, but it has no compiler application. Checks " <>
           "that need recon fail; the others work."}
    end
  end

  # "26" -> 26; pre-OTP 17 names like "R16B03" sort as older than anything.
  defp otp_major(release) do
    case Integer.parse(release) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp load_module(target, mod, :loaded) do
    {^mod, bin, file} = :code.get_object_code(mod)
    load_binary(target, mod, file, bin)
  end

  defp load_module(target, mod, :compiled) do
    {^mod, bin, _file} = :code.get_object_code(mod)

    with {:ok, {_, [debug_info: {:debug_info_v1, backend, data}]}} <-
           :beam_lib.chunks(bin, [:debug_info]),
         {:ok, forms} <- backend.debug_info(:erlang_v1, mod, data, []),
         forms = add_marker(forms),
         {:ok, ^mod, compiled} <-
           call(target, :compile, :forms, [forms, [:binary, :return_errors]], 15_000) do
      load_binary(target, mod, ~c"#{mod}.erl", compiled)
    else
      {:error, :beam_lib, _} -> {:error, "this tool's copy has no debug_info to compile from"}
      {:error, errors, _warnings} -> {:error, "compile failed: #{inspect(errors)}"}
      other -> {:error, inspect(other)}
    end
  end

  defp call(target, mod, fun, args, timeout) do
    with_footprint(target, {mod, fun, length(args)}, [mod, fun | args], fn ->
      raw_call(target, mod, fun, args, timeout)
    end)
  end

  # Every rpc spawns a process on the target to run it.
  defp raw_call(target, mod, fun, args, timeout \\ @rpc_timeout) do
    note_spawns(target)
    :rpc.call(target, mod, fun, args, timeout)
  end

  defp load_binary(target, mod, file, bin) do
    case call(target, :code, :load_binary, [mod, file, bin], @rpc_timeout) do
      {:module, ^mod} -> :ok
      other -> {:error, inspect(other)}
    end
  end

  defp add_marker(forms) do
    Enum.flat_map(forms, fn
      {:attribute, anno, :module, _} = form -> [form, {:attribute, anno, @injected_marker, true}]
      form -> [form]
    end)
  end
end
