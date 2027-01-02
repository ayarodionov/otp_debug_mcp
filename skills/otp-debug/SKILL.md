---
name: otp-debug
description: Debug a running Erlang/Elixir/OTP node with the otp-debug MCP server. Use when the user asks to investigate a live BEAM system - memory growth, slowness, stuck processes, crashes, message queue buildup - or mentions connecting to a running node.
---

# Debugging a live OTP node

You have the `otp-debug` MCP tools. Follow this playbook; do not improvise
raw introspection when a purpose-built tool exists.

## Workflow

0. **A node that already died?** No connection is needed:
   `crash_dump(path)` on its `erl_crash.dump` says why (the slogan's
   meaning, the biggest processes and mailboxes with their stacks, what
   was in the longest mailbox). Ask the user to copy the dump to this
   machine if it's on another one, or in a container or pod. A dump has
   no logs: if the node is back up, `recent_errors` there shows what led
   to it.
1. **Connect first.** `connect(node, cookie?)`. If the user didn't give a node
   name, call `connect()` without one: the server may have a default
   (`otp-debug-docker` sets it to the node it found in a container). If it
   has none, ask for the name (and check `epmd -names` on the target host for candidates).
   Its `uptime` is how long the node has run: if the user describes a
   problem older than that, the node restarted since, so say so.
   If connection fails, relay the hint in the error — it's usually the cookie
   or shortname/longname mismatch.
2. **Always start with `diagnose`.** Its `conclusions` state each problem
   once, from what several checks measured together, worst first, each
   with the checks it came from and a next step; `findings` are the checks
   that aren't ok, in full, and `ok` names the rest (`run_check` returns
   one of those; `verbose: true` returns them all, and is rarely needed).
   Report the conclusions to the user before drilling in. A conclusion
   says only what was measured: confirm it in the code before proposing a
   fix. With no conclusions and nothing not ok, say the node looks
   healthy now: don't look for a cause the measurements don't show. On a
   node already in trouble, `quick: true` reads it without the forced
   garbage collection and the trace sessions (about 2 s instead of 3).
   If `connect` reports a `cluster`, run `cluster` (compare) first instead:
   the node that stands out from the others is usually where the problem
   is. `connect` to it, then `diagnose` there.
3. **Drill into offenders**, don't re-scan:
   - Big message queue → `diagnose` already says whether it grows
     (`growth_per_s`), where the process is (`in`, `called_from`: the frame
     in the user's code) and who fills it (`senders`, with the shape of
     what they send). Then `process_info` on that pid (with `include_state`
     for gen_servers) and `module_code` or the source at `called_from`;
     `call_latency` for its time per message. `growth_per_s` 0 with no
     senders means it reads nothing: it's blocked where `in` says. On a node before OTP 27
     the senders aren't measured: `trace_calls` on the sending function.
   - `process_info` also gives the process's age, estimated from pid order
     (`younger_than_seconds` is a hard bound), and its supervisor's restart
     history. A young process under a supervisor with recent restarts is a
     restarted child, and `exited_during_check` means it just died again:
     look at `supervisor_restarts` for why.
   - OS memory (RSS) far above `memory_breakdown`'s total →
     `run_check(allocator_fragmentation)`: memory held in partly empty
     allocator carriers, and which allocator holds it.
   - Memory suspicion → `run_check(binary_leak)`, `run_check(ets_tables)`,
     then `snapshot(take)` → wait 30-60s of real load → `snapshot(diff)`.
     Only a growing delta proves a leak. `ets_table` on a large or growing
     table shows what's in it: keys from input never deleted, a few huge
     rows, a bag's hot key.
   - Intermittent failures or crash reports → `run_check(supervisor_restarts)`:
     its `restarting_children` carry the exit reason and stack trace (file
     and line) when a child dies during the sample; then `trace_calls` on
     the crashing function to see its arguments.
   - Errors the numbers don't show (users see failures, the node looks
     healthy) → `recent_errors`: crashes grouped by who and why, with the
     stack and the arguments of a `function_clause`, logged errors and
     warnings with where they were logged, and the errors in the node's log
     files from before it listened (an error at boot is there), or in
     RingLogger's in-memory buffer on a Nerves device (`ring_logger`). For
     rare errors, `watch_minutes` keeps listening in the background; call
     it again later, and with `stop: true` when done. If `diagnose`'s
     `logs` check says no file and no RingLogger keeps the node's logs,
     errors from before you connected are gone: start the watch early.
   - Before reading a cause or writing a fix in the user's checkout, or
     when a stack trace's line doesn't fit the source → `source_check`
     with the checkout's path. On `differs`, say so and don't quote that
     source as what runs: use `module_code`, or ask for the version
     deployed. `same_lines` is likely, not certain; say that too.
   - A fix or deploy that doesn't seem to take → `stale_code` (in
     `diagnose`): modules whose `.beam` on the code path differs from the
     code running, and processes still in a module's old code after a hot
     load.
   - Several nodes, or slowness when talking to one → `distribution` (in
     `diagnose`): each connection's traffic, and bytes waiting against the
     busy limit (past it, every sender to that node is suspended); then
     `cluster` to compare the nodes.
   - Calls time out, or something hangs → `call_chains` (in `diagnose`):
     a deadlock lists the processes calling each other with each one's
     request; a chain ends at the process holding everyone up; then
     `module_code` on their callbacks for where they call each other.
     `call_chains` sees a deadlock only while it lasts: one that a call
     timeout breaks after 5 s shows up afterwards in `recent_errors`'s
     `deadlocks`, the processes that crashed calling each other.
   - Slow requests on an Elixir node (Phoenix, Ecto, Oban, HTTP clients)
     → `telemetry` first: per route, query and job, the counts, p50/p95/max
     and the slowest example, from events the libraries already emit,
     much cheaper than tracing. `queue_time_ms` high on Ecto queries means
     the pool is exhausted.
   - A Phoenix app: LiveView pages sluggish, memory growing with open
     pages, a route that never runs → `phoenix`: LiveViews by view
     (memory, growth, the assigns holding it), slow LiveView callbacks
     and channel messages, shadowed routes, PubSub fan-out. For one page
     that misbehaves, in development: with `debug_attributes` on, its
     process's pid is in the browser, in `data-phx-pid` on the
     `[data-phx-main]` element (the live DOM, not the page's source).
     Read it with a browser tool or ask the user for it, then
     `process_info` and `trace_calls` with `process` on that pid.
   - A Hologram app: updates reaching some tabs late or not at all, tabs
     reconnecting, memory growing with open tabs → `hologram`: the tabs'
     server-sent event streams that are behind (broadcasts waiting, the
     heap against the cap at which Hologram kills a stream; one blocked
     writing to its client can pass the cap until its socket's
     send_timeout, 30 s on Bandit, closes it), streams closed in the
     window, the busiest channels, commands parked waiting for a stream
     to attach, sync sessions.
   - In a container (Docker, Kubernetes): latency spikes with moderate CPU,
     OOM kills → `diagnose`'s `vm_config` first: schedulers against the
     CPU quota and how often the kernel throttles it, memory against the
     container's limit, busy-waiting. Fixes go in vm.args or the limits.
   - Network latency or throughput: requests taking ~40 ms (or a steady
     extra delay) over TCP, sends blocking, a socket owner's mailbox
     growing → `socket_tuning`: per owner, nodelay with messages written
     in pieces (writes per read), {active, true} floods, senders blocked
     at high_watermark with send_timeout infinity, small buffers.
   - One gen_server slow to answer, callers timing out, with no telemetry
     → `call_latency` on it: per request, time waiting in its mailbox vs
     time handling, and which request takes the server's time. Wait much
     larger than handling means it's the bottleneck, behind other work.
   - A web service whose clients get connection resets, or wait before
     the first byte, while request times look fine → `bandit` (Phoenix,
     Bandit), `cowboy` (Cowboy, including Phoenix on plug_cowboy) or `yaws`: the
     connection limit and how full it is, acceptors waiting for room,
     what the busy connections or requests wait in, and connections
     refused at the limit (neither Thousand Island nor Ranch logs any of
     this). Ranch caps each connection supervisor, not the listener.
     For a Ranch listener with a protocol of its own (not HTTP), or
     clients that can't connect while those connected work → `ranch`:
     connections idle through the window, held open by a protocol with
     no receive timeout, slow readers, stuck handshakes, connection
     crashes. On
     Yaws, memory growing under steady traffic → `yaws`: cookie sessions
     started on every request pile up for an hour or more.
   - Requests slower with telemetry attached, metrics that stopped, or
     CPU creeping up in an app that attaches handlers at run time →
     `telemetry_handlers`: handlers too slow for the processes that emit
     their events, handlers detached after raising, handlers piling up.
   - EMQX (MQTT broker) problems: messages lost, clients disconnecting,
     a slow or overloaded broker → `emqx`: slow consumers (in flight
     unacknowledged, queues full, drops), client ids kicking each other
     off, its alarms, auth failures, rules and actions failing. EMQX 5
     needs the server started with ERL_FLAGS="-erl_epmd_port 4370".
   - RabbitMQ problems: publishers hanging, queues growing, consumers
     falling behind → `rabbitmq`: memory and disk alarms (while one is
     set every publisher is blocked), queues with no consumers, channels
     holding unacknowledged messages with no prefetch limit, connections
     in flow control. RabbitMQ listens for distribution on 25672: start
     the server with ERL_FLAGS="-erl_epmd_port 25672" when there's no
     epmd to ask (Docker).
   - ejabberd (XMPP server) problems: messages late or lost, memory
     growing, users not getting messages → `ejabberd`: client
     connections backed up (by memory: ejabberd queues on the heap, not
     in the mailbox), whether their socket is still open, offline queues
     full and bouncing, the message archive on Mnesia (dets) slowing
     every delivery. The Docker image needs the server started with
     ERL_FLAGS="-erl_epmd_port 5210" (its ERL_DIST_PORT).
   - Making code faster, or a busy node's CPU → `hot_spots` first (a
     sampling profiler: own time, the first frame of your code, GC share),
     then `profile` on that module, then `benchmark` the function: with a
     rewritten version loaded under another name (load_module, the user
     approving) to compare speed and that it returns the same, and with
     spawn_options (a larger min_heap_size) when it allocates a lot.
   - Queries slow, or failing with "connection not available and request
     was dropped from queue", on PostgreSQL (Postgrex, Ecto) → `postgrex`:
     the pool exhausted, who holds its connections and where (slow work
     inside a transaction), callers waiting; `server: true` for backends
     idle in a transaction and lock waits on the server.
   - Mnesia transactions slow, aborting or restarting, a table that
     can't be read, or a cluster that split → `mnesia`: the records
     waited for and where their lock holders are, restarts against
     commits, tables with no reachable copy, nodes down, overload and
     partition events.
   - Calls to a backend through shackle (marina, anchor, buoy) timing
     out or refused with {error, no_server} → `shackle`: connections down,
     one connection's backlog full while the others idle (a slow request
     holding up those behind it, head-of-line), timeouts and reply times.
   - A riak_core cluster (Riak KV, riak_core_lite) slow or losing
     requests → `riak_core` from any member: members down or unreachable,
     fallbacks, ownership changes stuck awaiting handoff, and the
     busiest vnode mailboxes across the cluster (a hot partition near its
     overload threshold). Vnodes growing in memory, or updates slowing
     as the system runs, with riak_dt in use → `riak_core` with
     `crdts: true`: sets and maps with more actors than partitions (the
     actor is a client, request or process, not the vnode), the largest
     values, deferred removes.
   - Some calls fail, but you can't see which or with what arguments
     (errors caught, or lost among many calls) → `trace_calls` with
     `exceptions: true`: only the calls that raise, with their arguments
     and where each was called from. Don't know which function raises?
     Give the process instead of a module (`process` and `exceptions:
     true`, no `module`): every exported function and BIF that raises in
     it, even when it catches the exception.
   - CPU suspicion → `run_check(schedulers)` first; OS CPU% lies about the
     BEAM (busy-wait). `scheduler_time` (in `diagnose`) says what
     busy schedulers spend the time on: Erlang code, garbage collection
     (`gc_share_of_work`), ports, or spinning. If schedulers are pegged running code, use `top_reductions`,
     then `profile` on the module the top process is running, to see which
     functions use the time. Narrow it to a function or a process if the
     module is busy. `profile` counts only time spent running: a function
     that's slow because it waits (receive, sleep, calls to other
     processes) shows little time, and `trace_calls` timestamps show it.
   - A function you can't find in the source, or a stack frame in a
     library's file (`gen_server.ex:887`, a router, a schema) →
     `module_code`: which functions a macro generated (`use GenServer`,
     routers, DSLs), the code that actually runs after macro expansion,
     and which function a `file:line` is in. Then trace or profile those
     functions by name like any other. On a stripped release the code is
     BEAM assembly, but where each function came from is still there.
4. **Confirm trends before concluding.** One snapshot is a guess; a diff is
   evidence. Prefer two diffs 60s apart for leak claims.
5. **What happened before you connected.** If a flight recorder runs on
   the node (`history` says so, or that there is none), `history` gives
   what rose and fell, when, and which processes and tables did it: read
   it early, since it covers the time the user is asking about. A
   recorder records from when it was started, never before. When the user
   expects a problem to come back, or asks to watch a node, suggest
   `record` (it asks the user first: it leaves a process on the node for
   up to a day, plus a day to read it).
6. **Waiting for a problem that comes and goes.** With a recorder
   running, `wait_for_problem` returns when a new problem shows in its
   samples, or after `wait_s` (up to 80) with nothing: call it again to
   keep waiting, and tell the user every few calls that you are still
   watching. Its first answer lists what was already wrong (not new).
   When it reports one, diagnose and drill into it at once, while it is
   happening, and use history for when it began.

## Safety rules (production nodes)

- Keep `trace_calls` limits small: ≤20 events, ≤10s, one module at a time.
  Never trace `gen_server` / `gen` / commonly-hot stdlib modules themselves.
- If `trace_calls` is refused because other tracing is active (this only
  happens on pre-OTP 27 nodes), someone may be debugging this node right now. Show the user what the refusal found
  and ask before retrying with `force: true`; forcing ends their tracing.
  Never set `force` on your own.
- Keep `profile` to one module and a few seconds on production nodes:
  counting slows every profiled call. Use `all_modules` only when the user
  agrees, and as with `trace_calls`, never set `force` on your own: show the
  user what the refusal found and ask first.
- `trace_port` shows real traffic (truncated): keep it short on production
  nodes, and as with `trace_calls`, never set `force` on your own.
- `process_info` with `include_state` sends a sys message to the process;
  skip it for processes already showing huge message queues.
- Do not use `remote_eval` unless the purpose-built tools can't answer AND
  the user has enabled it; never eval anything that mutates state without
  the user explicitly approving that exact expression.
- The server may be set to ask the user before each step
  (`OTP_DEBUG_MCP_CONFIRM`): then every tool call shows them a dialog
  first. Say what you're about to do and why before each call, so they
  can judge it. If they decline a step, don't run it again: ask them how
  to go on.
- Use `load_module` only when the user asks to try a fix on the node.
  Compile it first, with the target's OTP major version or an older one,
  and pass the `.beam`. The server shows the user an approval dialog. Tell
  them it's coming, and that the change lasts until the node restarts. If
  they decline, don't call it again unless they ask. After a load, check
  the fix with `diagnose`, `run_check` or `trace_calls`. Remind them that
  the real fix still needs deploying, and that `revert` undoes the load.
- `binary_leak` force-GCs processes — cheap, but mention it when running
  against production.

## Interpreting common patterns

- Queue growing on one process, many callers blocked in `gen_server:call` →
  single-process bottleneck; look for serialization through one gen_server
  (registry, single db connection, ets owner doing writes).
- `memory.binary` high and `binary_leak` finds big releases → refc binary
  leak; fix is `binary:copy/1` on retained sub-binaries or hibernation.
- `atom_table` with `growth_per_second` > 0, or `atom_count` growing in a
  diff → dynamic atom creation from input (both exclude the atoms this
  tool itself sends); `seconds_until_full` is when the node dies. Grep for
  `String.to_atom`, `list_to_atom`, `binary_to_term` without `:safe`.
- All schedulers ~1.0 → genuine CPU saturation. One scheduler pegged, rest
  idle, or latency spikes for every process now and then → native code
  holding a scheduler: `long_schedules` names the process (anything over
  10 ms there is a NIF or BIF), `module_code` marks its modules' NIFs,
  `trace_calls`/`profile` time them. A dirty CPU run queue that stays above
  zero → more dirty NIF work than the dirty schedulers can do.
- Port count climbing, sends blocking, or OS processes piling up → ports:
  `ports` (in `diagnose`) gives types, the owners holding most, write
  queues (`owner_blocked`: stuck sending to a slow peer) and external
  programs; a snapshot diff's `port_delta_by_type`/`port_delta_by_owner`
  name the leaking code; `port_info` for one port's socket options and
  stats; `trace_port` with `opened: true` shows who opens ports and whether
  they close. Sockets of the `socket` backend aren't ports: `ports` counts
  them, the other port tools don't see them.
- OS memory growing while `erlang:memory()` is flat → native memory:
  `native_memory`, then snapshot diffs (`native_memory_delta_mb` growing
  with `memory_delta` flat is a NIF or driver leak), then `native_code` for
  the libraries. A NIF crash takes the node down: no tool helps afterwards;
  suggest core dumps and OTP's debug/ASan emulators for the NIF's tests.
- `supervisor_restarts` with recent restarts → a crash loop. Below
  `max_restarts` it never fails over and shows up only as intermittent
  errors; `at_limit` means one more crash takes the supervisor and its
  siblings down. Restart churn also puts the supervisor at the top of
  `top_reductions`; that's not a CPU problem.
- Process count climbing in diffs → process leak: spawned tasks/monitors
  never terminating; check `supervision_tree` for unexpectedly huge
  simple_one_for_one/DynamicSupervisor child counts.
- `supervision_tree` shows each supervisor's restart history: the subtree
  with recent restarts is where a crash loop lives, and its strategy says
  what restarts with the crashing child (one_for_all: all its siblings).
