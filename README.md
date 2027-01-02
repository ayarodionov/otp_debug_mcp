# otp_debug_mcp

[![CI](https://github.com/ayarodionov/otp_debug_mcp/actions/workflows/ci.yml/badge.svg)](https://github.com/ayarodionov/otp_debug_mcp/actions/workflows/ci.yml)

> **Status: 0.19.0. [Releases](https://github.com/ayarodionov/otp_debug_mcp/releases).**
> Tested from Claude Code against live nodes on Erlang/OTP 26 to 29, on the
> same machine, over TLS distribution and across machines, with a test suite
> and CI on every push; CI builds and tests with Elixir 1.19 and 1.20.
> Still young: the TODO list below has the known gaps.

An MCP server that lets AI agents (Claude Code, Claude Desktop, Codex,
Cursor, GitHub Copilot, …; see [docs/clients.md](docs/clients.md))
connect to a **running** Erlang/Elixir/OTP node and debug it: not just raw
introspection primitives, but an encoded diagnostic playbook in the spirit of
[recon](https://ferd.github.io/recon/) and *Erlang in Anger*.

![Claude Code is told that a node keeps getting slower and using more memory, calls the otp-debug tools five times, and 28 seconds later names the process that can't keep up, the line it is stuck on, and the process flooding it](docs/demo/shop.gif)

A real session at the speed it ran, but for pauses cut to two seconds: the
[shop demo](examples/elixir) node, Claude Code with only these tools, and
one sentence about the symptom. (The recording is
[docs/demo/shop.cast](docs/demo/shop.cast), for `asciinema play`; notices
about the account it ran under are blanked out. `scripts/record_demo.py`
makes it again.)

## Quick start

1. **Install it.** One command has Claude Code download, verify, register
   it and install its skill: see [Install with Claude Code](#install-with-claude-code).
   Then restart Claude Code; `/mcp` lists `otp-debug`.
2. **Start a node with a problem**, from a checkout of this repository
   (it needs Elixir):

   ```sh
   examples/elixir/run.sh shop
   ```

3. **Describe the symptom** to Claude Code, as you would to a colleague:

   > `shop_ex@yourhost` keeps getting slower and using more memory. Find out why.

   It connects, runs `diagnose`, which says what is wrong and where to look
   next, checks that in the code, and answers with the cause and a fix.
   On your own node, give its name, and its cookie if it isn't the one in
   `~/.erlang.cookie`.
4. **Stop the demo:** `examples/elixir/run.sh stop`.

Not sure what to ask? In Claude Code, type `/mcp__otp-debug__help`: it
explains what the tools can do, by situation, with an example question
for each. `/mcp__otp-debug__investigate NODE SYMPTOM` starts an
investigation, and `/mcp__otp-debug__watch NODE MINUTES` starts a flight
recorder and waits for a problem to show. Other clients list the same
prompts in their own menus. `otp_debug_mcp --help` prints the same list
of situations, and the settings.

[docs/tutorial.md](docs/tutorial.md) is a short tutorial, from the first
session to your own nodes, problems that come and go, and production,
with best practices.

**Questions, ideas, feedback:** [Discussions](https://github.com/ayarodionov/otp_debug_mcp/discussions).
Ask in [Q&A](https://github.com/ayarodionov/otp_debug_mcp/discussions/categories/q-a),
suggest a check or a system to support in [Ideas](https://github.com/ayarodionov/otp_debug_mcp/discussions/categories/ideas),
or tell what it found on your system in [Show and tell](https://github.com/ayarodionov/otp_debug_mcp/discussions/categories/show-and-tell).
If the agent named the wrong cause or missed one, [open an issue](https://github.com/ayarodionov/otp_debug_mcp/issues/new/choose):
each such report becomes a demo and a blind case.

The rest of this README is reference: [the tools](#tools), [setup for
other clients](docs/clients.md) and [for production](docs/production.md),
[what to ask in which situation](#usage-scenarios), and [more demos](#demo-targets).

## Design

- **Hidden-node attach.** The server joins the target over Erlang distribution
  as a hidden node that accepts no connections itself (no listening port,
  nothing registered with epmd, and a random cookie of its own), so it
  requires **zero changes to the target application**:
  no dependency, no plug, no redeploy. It works on anything running on the
  BEAM (Erlang, Elixir, Gleam, LFE), unlike in-app servers such as Tidewave
  or extools.
- **Diagnosis-first tool design.** The agent's first call is `diagnose`, which
  runs a whole battery of checks and returns ranked findings with
  interpretations — instead of making the AI reconstruct BEAM operational
  knowledge from twenty `process_info` round-trips.
- **Conclusions, not data.** A problem shows in several checks at once: a
  process that can't keep up is a long mailbox in one, most of the node's
  memory in another, callers waiting in a third. `diagnose` puts them
  together and states each problem once ("`Shop.PriceCache` can't keep up:
  its mailbox grows by 24,739 a second; it is in `handle_cast/2` at
  `shop.exs:12`; all of it comes from `<0.108.0>`, as casts"), with the
  checks it came from and the next step. Checks that aren't ok follow in
  full, and those that are ok only by name, so the answer is a fifth of
  the size it would be with every check spelled out.
- **recon injected at connect time, only where missing.** recon's object
  code is loaded into the target over rpc, so recon-quality introspection
  works even on nodes that never shipped it. A target on an older OTP
  release than the tool can't load its compiled code, so there recon is
  compiled on the target from its abstract code (this needs the target's
  `compiler` application, which Elixir releases always include). If the
  target has its own recon, that copy is used as-is and never loaded over:
  replacing a loaded module and later purging it would kill processes
  running it, such as an operator's `recon_trace` session. `connect` reports
  which recon is in use.
- **Safe by default.** Every trace has hard caps on event count and
  duration and stops early if calls arrive too fast; every profile has a
  capped duration and a scope you choose; every rpc has a timeout;
  arbitrary `remote_eval` is disabled unless
  `OTP_DEBUG_MCP_ALLOW_EVAL=true`.
- **Nothing changes the node's code without you.** `load_module` asks you
  to approve every load in a dialog from your MCP client, even when you've
  allowed the tool in the client's permissions. A client that can't show
  the dialog gets a refusal.
- **Tracing never disturbs someone else's.** On OTP 27+ targets,
  `trace_calls` runs in its own isolated trace session
  (`trace:session_create/3`), so other tracing on the node (an operator's
  `recon_trace`, `dbg`, anything using `erlang:trace/3`) keeps running,
  even on the same function. On older targets it falls back to
  `recon_trace`, which turns off all tracing on the node when it starts and
  stops. There it first checks for other tracing and refuses, describing
  what it found, unless called with `force: true`. The bundled skill tells
  the agent to ask the user before forcing. `profile` and `trace_port`
  work the same way: their own sessions on OTP 27+, and a refusal on older
  nodes while anyone else traces.

### Compared with Voyager and observer_cli

[Voyager](https://github.com/software-mansion/voyager) and
[observer_cli](https://github.com/zhongwencool/observer_cli) also attach to
a running node from outside and can be driven by an agent. This compares
their documentation, for Voyager 0.3.2 and observer_cli 2.0.0, with this
tool, as of January 2027; "not documented" means we found no mention of it,
not that we tested for it.

| | otp_debug_mcp | Voyager | observer_cli |
|---|---|---|---|
| What it is | MCP server | Desktop app (macOS, Linux) with an MCP server built in | Command line for people, scripts and agents, and a live terminal UI |
| How an agent uses it | MCP, over stdio | MCP, over HTTP on loopback, while the app runs | Shell commands with JSON output and a published schema |
| The target needs | Nothing installed; recon is loaded into memory if missing | Nothing installed; a helper module is loaded into memory | `observer_cli` 2.0.0 and recon in the release, for the commands; the terminal UI can load itself |
| Target's OTP | 26 to 29 | 27 or later | 26 to 29 (JSON needs 27+ where the command runs) |
| Diagnosis | `diagnose`: conclusions drawn from many checks together, with the next step | Not documented: shows and ranks what's on the node | `diagnose`: findings on capacity pressure, with exit codes for scripts |
| Call tracing | Capped; its own trace session on OTP 27+, and on 26 refuses while anyone else traces | Yes, with match specs, a live log and saved sessions | One function in one process, without arguments or results; replaces existing node-wide tracing, and asks you to acknowledge that |
| Profiling by function | `profile`, `hot_spots` | Not documented | Not documented |
| Crash dumps | `crash_dump` | Not documented | Not documented |
| Tools for libraries | Phoenix, Bandit, Cowboy, Postgrex, RabbitMQ and [others](#tools) | Not documented | Mnesia |
| Changing code | `load_module`, with your approval each time | Not documented | Not documented |
| License | MIT | Source-available, not open source: free for individuals, non-profits and companies of up to 10 people | MIT |

Which to use:

- **Voyager** to look around a node yourself, in a graphical app, or to
  reach it through an SSH tunnel the app sets up.
- **observer_cli** for a live view in a terminal, or for scripts and CI
  that need stable output and exit codes, where you can add it to the
  release.
- **otp_debug_mcp** to give an agent a symptom and get the cause, on a node
  you can't or don't want to change, or from the crash dump of one that
  died. It has no user interface of its own.

## Tools

| Tool | Purpose |
|---|---|
| `connect` | Attach to a node (name + optional cookie, or the server's default node) as a hidden node; says how long the node has run, and whether it's in a cluster |
| `diagnose` | Full health battery: conclusions drawn from the checks together (what is wrong, how fast it grows, where in the code, who causes it), the checks that aren't ok in full, worst first, and the names of the rest; `verbose: true` for every check in full, `quick: true` for only the checks that read the node (no forced garbage collection, no tracing) |
| `run_check` | One check: `vm_config` (the VM's setup against what it runs on: schedulers against the container's CPU quota, and how often it's throttled; memory against the container's limit; limits in use; busy-waiting, debug logging), `message_queues`, `call_chains`, `supervisor_restarts`, `binary_leak`, `memory_breakdown`, `allocator_fragmentation`, `process_count`, `atom_table`, `ets_tables`, `ports`, `native_memory`, `native_code`, `stale_code` (old code still running after a hot load, modules unlike their `.beam` on the code path), `logs` (where the node's logs go, and whether a file keeps them), `distribution` (connections to other nodes: traffic, and bytes waiting against the busy limit), `schedulers`, `scheduler_time` (where scheduler time goes: Erlang code, garbage collection, ports, I/O polling, busy-waiting), `long_schedules`, `socket_traffic`, `top_reductions` |
| `recent_errors` | The errors the node logs, grouped by who failed and why: crashes with their stack and the reports they caused, error and warning messages with where they were logged, and the errors in the node's log files from before, and processes that crashed calling each other (a deadlock a call timeout ended); listens for a window, or in the background |
| `crash_dump` | Why a node died, from its `erl_crash.dump`: what the slogan means, the process that was running, the biggest processes and mailboxes with their stacks, the first messages of the longest mailbox, memory, ETS and ports; no connection needed |
| `process_info` | Deep-inspect one process: recon:info, an age estimate, its supervisor's restart history, optional `sys:get_state` |
| `supervision_tree` | Render an application's supervision tree, with each supervisor's strategy and restart history |
| `ets_table` | What's in one ETS table: its type, protection, owner and heir, its first rows, and a bounded scan for the average and largest rows and, for a bag, the most repeated keys |
| `socket_tuning` | Every TCP and UDP socket, grouped by owner, with its options and traffic over a window, and what to tune: Nagle with messages written in pieces (`nodelay`), `{active, true}` flooding a mailbox, senders blocked at the high watermark with no send timeout, small read buffers, idle connections without keepalive |
| `port_info` | Deep-inspect one port: a socket's addresses, statistics and options, an external program's OS pid, its owner and queue |
| `call_latency` | How long one gen_server makes its callers wait, and why, without telemetry: calls by request, split into time waiting in the mailbox and time handled (p50, p95, max), casts and other messages, how busy the server was, who waited longest |
| `trace_calls` | Rate-limited call tracing (isolated trace session on OTP 27+, recon_trace before); with `exceptions: true`, only the calls that raise, with their arguments and caller; with `process`, one process's calls, and with no module, every function that raises in it |
| `trace_port` | A port's traffic, or the ports opened and closed in a window with who opened them; rate-limited, in its own trace session on OTP 27+ |
| `cowboy` | A Cowboy web server, through Ranch under it: its listeners and connection limits (per connection supervisor), acceptors blocked waiting for room, idle and WebSocket connections, the requests in flight grouped by where they wait and those running through the whole window, timeouts and routes, and over the window Ranch's accept rate and, with cowboy_telemetry, requests by status, the slowest routes and handler crashes |
| `ranch` | Ranch listeners, any protocol (Cowboy's HTTP, RabbitMQ's AMQP, your own): limits per connection supervisor, acceptors waiting for room, connections by where they are in the protocol's code, connections idle through the window (held open with no timeout), stuck in a handshake or writing to a slow reader, and connection crashes by reason |
| `yaws` | A Yaws web server: each listening server's virtual servers and appmods, its connections against `max_connections`, what its acceptor processes are doing (each connection is one, and runs `out/1`), the requests in flight grouped by where they wait and those running through the window, and its cookie sessions: how many, how fast they grow, how many were used only once |
| `rabbitmq` | RabbitMQ: cluster and partitions, memory and disk alarms (which block every publisher), queues by messages ready and unacknowledged with their consumers and growth, channels holding unacked messages and their prefetch, connections in flow control or blocked |
| `emqx` | EMQX, the MQTT broker: cluster, overload protection, its alarms, listeners, clients, and its counters over a window (messages dropped by reason, sessions taken over, auth failures), clients that can't keep up (in flight, queued, dropped), client ids reconnecting, rules and actions failing |
| `ejabberd` | ejabberd, the XMPP server: cluster, users online, client connections backed up (by memory, as ejabberd queues on the heap) with their socket and what they're doing, offline queues full and bouncing, the message archive on Mnesia and how slow it is, busy MUC rooms and ejabberd processes |
| `hot_spots` | Where the CPU goes, by function, without tracing: a sampling profiler over the busiest processes' stacks, with own time, time with callees, the first frame of your code, the hottest stacks and the share in garbage collection |
| `benchmark` | A function measured on the node, and compared: time per call (p50 to max), reductions per call, calls a second, for each function and set of spawn options, and whether each returns what the first does: for tuning a rewrite, or a process setting such as `min_heap_size` |
| `postgrex` | Postgrex connection pools (Ecto's Postgres repos too): connections up or reconnecting, idle or checked out, who holds each and where in their code (and whether in a transaction while doing something else), and the callers waiting; with `server: true`, `pg_stat_activity` and lock waits matched to those connections |
| `mnesia` | Mnesia: its nodes and tables (storage, size, memory, copies, whether any is reachable), commits, aborts and restarts a second, the records transactions wait for a lock on (sampled through the window) with where their holders are in the code, Mnesia's own mailboxes, and its system events in the window (overload, partitions, nodes down) |
| `telemetry_handlers` | The telemetry handlers attached: their events and functions, and what they cost: how many processes are inside each at a time and about how long it takes per event (handlers run in the emitting process), from sampling stacks; handlers that raised and were detached in the window; functions that don't exist; one function attached twice; handlers piling up |
| `shackle` | shackle client pools (and marina, anchor, buoy built on them): each pool's backend, size, backlog and retries, each connection up or reconnecting with its requests in flight, the callers waiting for a reply by where they called from, and over a window replies and their times, timeouts and calls refused, from shackle's telemetry |
| `phoenix` | A Phoenix application: endpoints and their settings, routes made unreachable by an earlier one, LiveView processes by view (memory, growth, and which assigns hold it), whether LiveView's debug annotations are on (they put a page's pid and template lines in its HTML), channels, PubSub topics by subscribers, and LiveView callbacks, channel messages and requests over a window, slowest first |
| `hologram` | A Hologram application's server side: its version and processes, the tabs' server-sent event streams (one process each) and those behind, with broadcasts waiting and the heap against the cap at which Hologram kills a stream (a stream blocked writing to its client isn't collected, so it can pass the cap until its socket's send_timeout ends the write: 30 s on Bandit), streams closed in the window, the channels most streams bind, the subscription registry and the commands parked in it waiting for a stream, Hologram.PubSub's topics, sync sessions, and Hologram's named processes backed up |
| `bandit` | A Phoenix or Bandit web server, through Thousand Island under it: where it listens, its connection limit and how full it is, acceptors waiting for room, connections idle or busy (the busy ones grouped by where they wait), and over a window requests by status, the slowest routes, socket errors and connections refused at the limit, which nothing logs |
| `riak_core` | A riak_core cluster (Riak KV, riak_core_lite) from one member: members and whether they're reachable, the claimant, ownership and the changes awaiting handoff, fallback vnodes, the busiest vnode mailboxes on every member, handoffs, services, and riak_core's own ringready and transfers; with `crdts: true`, the riak_dt sets and maps its vnodes hold: size, actors, deferred removes |
| `telemetry` | What the node's `:telemetry` events say over a window: Phoenix requests by route, Ecto queries by table and query (with pool wait time), Oban jobs, HTTP client calls, each with count, p50/p95/max and the slowest example, and the errors of exception events |
| `profile` | Where the CPU time goes, by function: calls, own time and memory per function over a short window, for one module, one function or one process |
| `module_code` | What a module really contains, macro-generated functions included: each function's origin (written in the module, or generated by which macro, called where), a function's code after macro expansion, and which function a stack frame's `file:line` is in |
| `source_check` | Whether a source checkout on your machine is the version the node runs, before a cause is read or a fix written there: every module defined in it that the node has loaded, its compiled code against the checkout's builds, and the line each function is on, which needs no build and works with a stripped release; which modules and functions differ, the versions of the node's applications, and the checkout's commit and uncommitted changes. An edit that moves no function shows only against an up-to-date build. It reads files and compiles nothing |
| `cluster` | Every node of the target's cluster at once: compare them (outliers, partitions), diagnose them all, or snapshot them all to see which grows |
| `snapshot` | Take / diff system snapshots — trends beat point-in-time numbers; diffs exclude the atoms and code this tool itself adds, and say when atoms, processes, ports or the container's memory reach their limit at that rate |
| `record` | A flight recorder: a process on the node that samples it every few seconds (memory by category, process, port and atom counts, the processes with the most memory, the longest mailboxes and the most CPU with their names and where they are, the largest ETS tables) and keeps the last hour or more, whether or not the tool is connected; it stops after the time you give (up to a day) and keeps its recording readable for a day more. Nothing is loaded onto the node. A sample reads every process a few times (about 3.5 s of work with 300,000 processes), so the recorder spaces its samples out to stay under a tenth of one scheduler, and says so. It records from when it starts, so start it before the next incident |
| `history` | What the recorder saw, as conclusions with times: what rose or fell, from when to when, which processes' mailboxes and memory grew and where they were, which tables grew, the busiest process, and when what still grows reaches its limit |
| `wait_for_problem` | Watch mode, on the recorder's samples: waits (up to 80 s a call; call again to keep watching) until a problem appears that wasn't there when watching began, and says what it is. The first call lists what was already wrong; each problem is reported once |
| `remote_eval` | Arbitrary Erlang eval on the target (opt-in, off by default) |
| `load_module` | Hot-load a fixed module's `.beam` onto the node to try a fix, or revert it, each time only with your approval |

The diagnostic checks live in `lib/otp_debug_mcp/checks.ex`; each returns
structured findings plus an interpretation telling the agent what the numbers
mean and what to look at next. `supervisor_restarts` finds crash loops: it
reads every supervisor's own restart history (including `DynamicSupervisor`),
flags supervisors one crash away from giving up, and names the children
restarting right now, with the exit reason and stack trace of one seen to
die. `call_chains` finds who waits on whom: deadlocks (processes calling
each other), chains of calls, and the processes most waited on.

### Trying a fix on the live node

Compile the fix as usual (`mix compile`, `rebar3 compile`, `erlc`) and ask
the agent to load it:

> I've fixed `payments_gateway.erl` and compiled it to
> `_build/default/lib/payments/ebin`. Load it onto `payments@staging`, then
> check that the crashes stop.

`load_module` reads the `.beam` file and asks you, in your client, to
approve that exact code on that node. The dialog shows the md5 and path of
the new code and of the version running now. In Claude Code it looks like
this:

```
MCP server "otp-debug" requests your input
Load new code for payments_gateway on payments@staging?
New code: md5 2097d2e9edaf7d52e3bf00103def52e3, /home/you/payments/_build/...
Running now: md5 247da95dfc69d91ae70a39b0ee346b88, /opt/payments/lib/payments-1.4.0/ebin/...
❯ * Load it: ☐
      Every process at once, until the node restarts
  Accept    Decline
```

Tick the box and accept to load it. Declining, or pressing Esc, loads
nothing, and the agent is told not to ask again unless you say so. If the
file changes after the dialog appears, you're asked again. The approval
can't come from the agent: it's your answer to a form your client shows
you, and the tool can't be called around it.

The load works like `nl/1` in a shell. Every process switches to the new
code on its next call into the module, and the node's own files aren't
changed, so a restart brings back the old version.
`load_module(revert: "payments_gateway")` goes back to the version on the
node's code path, also only once you approve. The tool doesn't purge code
that's still running, so it never kills a process. A process still in a
function of an older version blocks the next load of that module, and the
tool says which processes those are. It doesn't replace OTP's own modules,
like `lists` or `gen_server`.

The dialog needs a client that can ask you mid-call: one using MCP
2026-07-28 with form elicitation, as Claude Code does. Other clients get a
refusal and nothing is loaded: it names the MCP version the client speaks,
and says what to do instead (another client, or `l(Module)` in a remote
shell). In `claude -p` there's nobody to answer, so loads are always
refused. [Walkthrough 4](docs/walkthroughs.md#4-trying-the-fix-on-the-live-node)
is a whole recorded session of it.

### Asking before every step

To approve the investigation step by step, start the server with
`OTP_DEBUG_MCP_CONFIRM`:

| Value | The server asks before |
|---|---|
| `off` (the default) | nothing but `load_module`'s loads |
| `changes` | each step that does something on the node beyond reading it: connecting (which may load recon there), `diagnose` (it forces garbage collections and briefly turns on microstate accounting and a trace session), checks that do the same, tracing, profiling, `recent_errors`, `telemetry`, `telemetry_handlers`, `bandit`, `cowboy` and `shackle` (which attach a handler while they listen), `mnesia` (which subscribes to its events), `benchmark` (which runs the functions it measures), `postgrex` with `server` (which opens a connection to the database), `process_info` with the process's state, `riak_core` with `crdts` (it asks the vnodes for their state), `cluster`, `record` (which leaves a recorder process on the node), and `remote_eval` |
| `all` | every step, reads included |

In Claude Code:

```sh
claude mcp add otp-debug --scope user -e OTP_DEBUG_MCP_CONFIRM=all -- "$server" start
```

or `"env": { "OTP_DEBUG_MCP_CONFIRM": "all" }` in a client's JSON config.
Each step then shows a dialog first: the tool, the node, what it does
there, and its arguments.

```
MCP server "otp-debug" requests your input
Run diagnose on payments@prod-2?
Runs every check: reads the node's processes, memory, ports, ETS, logs and
code; forces a garbage collection in every process (binary_leak); ...
  Accept    Decline
```

Accept runs it. Decline, or Esc, runs nothing, and the agent is told not
to run it again but to ask you how to go on. The answer counts only for
that call, with those arguments. The setting is the server's: unlike a
client's own permission prompt, an "always allow" in the client doesn't
skip it, and the dialog says what the step does to the node. It needs a
client that can ask you mid-call (MCP 2026-07-28 form elicitation, as
Claude Code and Codex do): other clients, and `claude -p`, where nobody can
answer, get a refusal and nothing runs. The refusal names the MCP version
the client speaks and the settings that work with it.

Clients also have their own per-call prompts, which work alongside it.
Claude Code asks before each MCP tool call unless you allowed the tool:
answer "Yes" rather than "don't ask again", or put `"ask":
["mcp__otp-debug"]` under `permissions` in its settings to keep asking.
For other clients, see [docs/clients.md](docs/clients.md).

To change the setting, re-register the server with the new value and
reconnect it. It can't be changed while the server runs: it's read from
the environment the client starts the server with, so the agent can't
turn off the approvals that check it.

```sh
claude mcp remove otp-debug -s user
claude mcp add otp-debug --scope user -e OTP_DEBUG_MCP_CONFIRM=changes -- "$server" start
```

Then in Claude Code, `/mcp`, choose `otp-debug`, and Reconnect (or restart
Claude Code). The new server process doesn't keep the old one's
connection, so the agent connects to the node again. In other clients,
edit the `env` block of the server's config and restart or reconnect it.

[talks/step-by-step.pptx](talks/step-by-step.pptx) is a talk, with speaker
notes, that goes through one investigation (the crash loop of scenario 6)
dialog by dialog with `OTP_DEBUG_MCP_CONFIRM=all`, declining one step.

### Read-only mode and the audit log

With `OTP_DEBUG_MCP_READ_ONLY=true` in the server's environment, every
step that would change something on the node is refused, with no dialog:
tracing, profiling, forcing garbage collections, attaching handlers,
asking a process for its state, the flight recorder, `remote_eval` and
`load_module`. Two steps run in their reading form instead: `diagnose`
as with `quick`, and the mailbox check without tracing who sends.
`connect` still loads recon onto a node that lacks it, since most checks
need it; its code runs only when this tool calls it.

Every tool call is also written to an audit log, one JSON line each:
when, which node, which tool with which arguments, whether it reads the
node or changes something there, and what came of it (ran, failed, asked
the user, declined, refused in read-only mode). It's
`~/.local/state/otp_debug_mcp/audit.jsonl` unless
`OTP_DEBUG_MCP_AUDIT_LOG` names another file, or is `off`. A cookie
given to `connect` is never written.

```sh
claude mcp add otp-debug --scope user -e OTP_DEBUG_MCP_READ_ONLY=true -- "$server" start
tail -f ~/.local/state/otp_debug_mcp/audit.jsonl
```

## Setup

### Install with Claude Code

Claude Code can do the whole installation: download the release for your
machine, verify it, register it and install the skill. It asks before each
command, so you see everything it does. In a terminal:

```sh
claude "Install otp_debug_mcp from https://github.com/ayarodionov/otp_debug_mcp \
by following its README: download the latest release for this machine, \
verify its checksum, register it with Claude Code for all projects \
(replacing any existing otp-debug registration), and install the skill. \
Check that each step worked."
```

To build from source instead, ask for that, and say where to clone it.
Then quit Claude Code and start it again: it loads MCP servers when it
starts, and `/mcp` should list `otp-debug` as connected. Or install by
hand, as below.

### Download a release

[Releases](https://github.com/ayarodionov/otp_debug_mcp/releases) bundle
their own Erlang runtime, so nothing else needs installing. They're built
for:

- macOS on Apple silicon (`macos-arm64`)
- Linux on x86_64 and arm64 (`linux-x86_64`, `linux-arm64`), with glibc
  from Ubuntu 22.04 or later and OpenSSL 3 (`libcrypto.so.3`)

Set `target` to `macos-arm64`, `linux-x86_64` or `linux-arm64`:

```sh
vsn=0.19.0
target=macos-arm64
base=https://github.com/ayarodionov/otp_debug_mcp/releases/download/v$vsn
curl -fLO "$base/otp_debug_mcp-$vsn-$target.tar.gz"
curl -fLO "$base/otp_debug_mcp-$vsn-$target.tar.gz.sha256"
shasum -a 256 -c "otp_debug_mcp-$vsn-$target.tar.gz.sha256"
mkdir -p ~/.local && tar -xzf "otp_debug_mcp-$vsn-$target.tar.gz" -C ~/.local
ls ~/.local/otp_debug_mcp/bin
```

`shasum` should print `OK`, and `ls` should list `otp_debug_mcp`.

The server is then `~/.local/otp_debug_mcp/bin/otp_debug_mcp`. The
binaries aren't signed: on macOS, an archive downloaded with a browser
rather than `curl` is quarantined, and the server won't start until you
run `xattr -dr com.apple.quarantine ~/.local/otp_debug_mcp`.
`~/.local/otp_debug_mcp/bin/otp_debug_mcp --help` prints the command to
register it and every setting, and `--version` its version.

### Build from source

Needs Elixir 1.19 or 1.20 and Erlang/OTP 27 or later. Clone the repository
anywhere you like, then build in it:

```sh
git clone https://github.com/ayarodionov/otp_debug_mcp.git
cd otp_debug_mcp
mix deps.get
MIX_ENV=prod mix release
```

The server is then `_build/prod/rel/otp_debug_mcp/bin/otp_debug_mcp` in
that directory.

### Or use the Docker image

For nodes in Docker containers, the server can run in a container
beside them, from the image published with each release:

```sh
docker pull ghcr.io/ayarodionov/otp_debug_mcp:0.19.0
```

[Targets in Docker containers](docs/production.md#targets-in-docker-containers)
says how to register it. `bin/otp-debug-docker` in a downloaded release
finds the container, the node's name and its cookie, and starts the image
on the app container's network. For nodes on your machine, use a
downloaded release or a build from source.

### Register it with Claude Code

First say where the server and the skill are. For a downloaded release:

```sh
server=~/.local/otp_debug_mcp/bin/otp_debug_mcp
skill=~/.local/otp_debug_mcp/skills/otp-debug
```

For a build from source, set `checkout` to the directory you cloned and
built in, replacing `/path/to/otp_debug_mcp`:

```sh
checkout=/path/to/otp_debug_mcp
server=$checkout/_build/prod/rel/otp_debug_mcp/bin/otp_debug_mcp
skill=$checkout/skills/otp-debug
```

Then register the server (`--scope user` makes it available in every
project) and install the skill, so Claude follows the debugging playbook:

```sh
claude mcp add otp-debug --scope user -- "$server" start
mkdir -p ~/.claude/skills && cp -R "$skill" ~/.claude/skills/
```

`claude mcp get otp-debug` should show the server's path, and `/mcp` in
Claude Code should list `otp-debug` as connected. If `claude mcp add` says
`otp-debug` already exists, an earlier registration is in the way: remove
it with `claude mcp remove otp-debug --scope user` and add it again. A
build from source runs whatever was built last, so run `mix release`
again after updating the checkout.

Or as a `.mcp.json` entry. JSON expands neither `~` nor variables, so
`command` must be the server's full path, the one `server` holds above
(`echo "$server"` prints it):
`/Users/you/.local/otp_debug_mcp/bin/otp_debug_mcp` for a downloaded
release, or `/path/to/otp_debug_mcp/_build/prod/rel/otp_debug_mcp/bin/otp_debug_mcp`
for a build from source. For a downloaded release:

```json
{
  "mcpServers": {
    "otp-debug": {
      "command": "/Users/you/.local/otp_debug_mcp/bin/otp_debug_mcp",
      "args": ["start"],
      "env": { "OTP_DEBUG_MCP_ALLOW_EVAL": "false" }
    }
  }
}
```

For Codex, Cursor, GitHub Copilot or Claude Desktop, see
[docs/clients.md](docs/clients.md).

Notes:

- **Name mode is automatic.** `connect` starts distribution on demand in the
  mode the target uses: shortnames for `app@host` (the Mix release default),
  longnames for `app@1.2.3.4` or `app@host.domain`. Connecting to a target
  in the other mode switches modes, dropping the previous connection.
- **Reconnects.** If the target restarts, the next tool call reconnects and
  re-injects recon. If it's down, tools report `connection_lost`.
- **Cookie.** Without a `cookie` argument, the server uses the
  `OTP_DEBUG_MCP_COOKIE` environment variable if it's set, which keeps a
  production cookie out of the conversation, and otherwise
  `~/.erlang.cookie`, which matches `iex --sname`/`erl -sname`. Mix releases
  generate their own cookie (`RELEASE_COOKIE`, or `releases/COOKIE`).
- **Production nodes.** [docs/production.md](docs/production.md) covers
  firewalls and fixed distribution ports, targets that listen only on
  loopback (with an SSH tunnel recipe), and TLS distribution.
- **Docker.** For a node in a container, `bin/otp-debug-docker` in the
  release finds its name and cookie and runs the server in a container
  beside it: no changes to the app, no ports published. Or publish the
  node's port. [Targets in Docker containers](docs/production.md#targets-in-docker-containers)
  has both.
- **Kubernetes.** For nodes in pods, `bin/otp-debug-k8s` in the release
  runs the server as a pod in the app's namespace for each session,
  with the cookie from the app's Secret. [Targets in Kubernetes](docs/production.md#targets-in-kubernetes)
  has the set-up, the permissions it needs, and port forwarding.
- **Nerves devices.** [docs/nerves.md](docs/nerves.md) starts distribution
  on a device, on the local network or on loopback behind `nerves_ssh`
  (with the one SSH option that lets the tunnel through), and says what
  differs there: `recent_errors` reads RingLogger's in-memory log, crash
  dumps sit on the device, and 32-bit boards.
- **Pids look the same everywhere.** Every tool prints the target's pids
  and ports the way the target itself does (`<0.107.0>`), matching trace
  output and `remote_eval`, and `process_info` accepts them as given.
- **Erlang or Elixir syntax.** Terms from a plain Erlang node are shown in
  Erlang syntax, from an Elixir node in Elixir syntax.
- **stdout is the protocol stream.** All logging goes to stderr, and IO from
  the target during rpc calls and traces is redirected away from stdout.

Then, in Claude Code:

> Connect to myapp@127.0.0.1 and find out why memory keeps growing.

### Stop, restart or remove it

Claude Code starts the server when a session starts and stops it when
the session ends, so there's no server to stop by hand. In a session,
`/mcp` → `otp-debug` has:

- **Reconnect**: stops the server and starts a fresh one, which forgets
  its connections and snapshots. Use it after installing a new release
  or running `mix release` again, so the session runs the new build, or
  if the server stops responding.
- **Disable**: stops the server and keeps it off in this project. **Enable**,
  in the same place, brings it back.

Stopping the server closes its connections to the target nodes. They
carry on as before, except that recon modules the tool loaded stay
loaded until the node restarts. Claude Code can't run `/mcp` for you, so
use the menu for these two.

To remove it from your machine, take out what the install put in:

```sh
claude mcp remove otp-debug --scope user
rm -rf ~/.claude/skills/otp-debug
```

`claude mcp list` should no longer show `otp-debug`. If you also
registered it for one project (`--scope project` or `local`, or an entry
in a `.mcp.json`), run `claude mcp remove otp-debug` in that project too.
Then delete the server: for a downloaded release, that's

```sh
rm -rf ~/.local/otp_debug_mcp
```

and for a build from source, the directory you cloned and built in.

Like any Erlang node, the server starts `epmd`, the port-mapper daemon on
port 4369, if it isn't running yet, and `epmd` keeps running after the
server stops. It's harmless and other Erlang nodes use it too. If
`pgrep -fl epmd` shows it running from `~/.local/otp_debug_mcp`, stop it
before deleting that directory:

```sh
~/.local/otp_debug_mcp/erts-*/bin/epmd -kill
```

It refuses with "Killing not allowed - living nodes in database" while
any node is registered (`epmd -names` lists them); stop those first, or
leave `epmd` running.

For Codex, Cursor, GitHub Copilot or Claude Desktop, also take `otp-debug` out
of their MCP config, and delete the playbook files
[docs/clients.md](docs/clients.md) had you create
(`~/.agents/skills/otp-debug`, `.cursor/rules/otp-debug.mdc`, `.github/instructions/otp-debug.instructions.md`).

Claude Code can do the removal too, asking before each command:

```sh
claude "Remove otp_debug_mcp from this machine, following the README at \
https://github.com/ayarodionov/otp_debug_mcp: remove the otp-debug MCP \
server from every Claude Code scope it's registered in, remove the \
otp-debug skill, stop epmd if it runs from the release and no nodes are \
registered, and delete the installed release. If it was built from \
source, show me the checkout and ask before deleting it. Check that \
each step worked."
```

That session starts its own `otp-debug` server from the release it's
deleting, which keeps running until you quit the session; that's
harmless, as nothing else uses it.

Or to upgrade to the latest release:

```sh
claude "Upgrade otp_debug_mcp to the latest release from \
https://github.com/ayarodionov/otp_debug_mcp by following its README: \
download the release for this machine, verify its checksum, replace the \
installed one in ~/.local/otp_debug_mcp, and copy its skill to \
~/.claude/skills again. Check that each step worked."
```

Then use `/mcp` → `otp-debug` → **Reconnect** in any session that's
already running, so it uses the new release.

## Typical agent workflow

1. `connect(node: "myapp@127.0.0.1")`; if the node is in a cluster, it says
   so, and `cluster()` compares every node to find the one that differs
2. `diagnose()` → conclusions, then the checks that aren't ok
3. Drill in: `process_info` on offenders, `supervision_tree` for context,
   `trace_calls` to see live traffic
4. `snapshot(take)` → wait → `snapshot(diff)` to confirm leaks/trends

The Claude Code skill installed in [Setup](#register-it-with-claude-code),
`skills/otp-debug/SKILL.md`, encodes this workflow, so Claude follows it
automatically. Every other client gets a short form of it from the server
itself, as the MCP `instructions` it sends when a session starts: the
workflow, which tool to reach for by symptom, and the safety rules.

## Usage scenarios

[docs/scenarios.md](docs/scenarios.md) walks through each of these with an
example prompt, the tools involved, and what to watch out for:

- **Production problems:** memory growth, slow requests, high CPU, stuck
  processes and call timeouts, approaching system limits, crash loops and
  intermittent failures, errors only the logs show, a node that died, one
  bad node in a cluster, incident triage, NIFs
  that block a scheduler or leak native memory, leaking sockets and
  external programs, slow peers, garbage collection eating the CPU,
  traffic between nodes, a web server refusing or stalling connections,
  a riak_core cluster in trouble
- **Understanding and verifying:** tracing a runtime problem to the code in
  your repo, seeing what a function really receives, what's in an ETS
  table, verifying a fix or a deploy, a deploy or hot load that didn't
  take, trying a fix on the live node, code that macros generated,
  watching a load test, learning an unfamiliar system
- **Other targets:** Erlang products you didn't write (message brokers,
  databases), and your own node during development

It ends with a checklist for production use and the scenarios the tool
doesn't support yet. [talks/three-scenarios.pptx](talks/three-scenarios.pptx)
is a 15-minute talk, with speaker notes, on three of them: a crash loop
and its fix tried on the live node, errors only the logs show, and a node
that died.

[docs/walkthroughs.md](docs/walkthroughs.md) has whole sessions to
follow along with on the demo nodes below: the prompt, every tool call
with its real result, and the conclusion, for a mailbox that never
drains, a crash loop, one bad node in a cluster, trying the crash loop's
fix on the node with `load_module`, a bug that exists only in code a
macro generated, a Phoenix route shadowed by one `resources` generates,
NIFs that block a scheduler and leak native memory, leaking sockets and
external programs with a slow peer, errors only the logs show, a node
that died, from its crash dump, two gen_servers that deadlock, a Phoenix
API seen through its telemetry, failures that nothing logs, what's in an
ETS table, CPU spent collecting garbage, a fix deployed but never loaded,
a link between nodes saturated, a Bandit server out of connections, a
Cowboy server whose acceptors wait for room, a Yaws server starting a
session on every request, a shackle pool with one connection held up,
a Ranch server whose dead connections keep new clients out, a LiveView
dashboard whose assigns keep every order,
telemetry handlers piling up, Mnesia transactions waiting on one record, a Postgrex pool held up by
a payment call, profiling and tuning a slow function, an EMQX broker with a slow
consumer and a client-id clash, a RabbitMQ broker whose memory alarm blocks
its publishers, a service throttled by its container's CPU quota, a
gen_server whose callers wait behind one slow request, quotes slowed by
Nagle's algorithm, an ejabberd server with a bot that reads
slowly, its archive on Mnesia and an offline queue full, a
riak_core cluster with a member down and a vnode swamped, and riak_dt
sets whose actors pile up.

[docs/plausible-but-wrong.md](docs/plausible-but-wrong.md) runs six
"Plausible but wrong" examples from the books Learning Erlang from Claude
and Learning Elixir from Claude, each on a live node, and shows an agent
given only the symptom finding each one with these tools.

## Demo targets

`examples/` has demo nodes in each BEAM language, each with a bug for the
tool to find. Each directory's `run.sh` builds and starts them in the
background, on this host with `-sname`, and `run.sh stop` stops them:

| Language | Directory | Demos |
|---|---|---|
| Elixir | [examples/elixir](examples/elixir) | a healthy node, for checking that an agent says so, a mailbox that never drains, a crash loop, a cluster with one bad node, a billing service whose macro DSL records every charge twice, a Phoenix API whose search route is shadowed by one `resources` generates, a LiveView dashboard whose assigns keep every order and whose Refresh blocks it, a Bandit API out of connections, a Cowboy API whose slow route leaves no room for the fast ones, a Yaws API whose cookie sessions pile up, a shackle pool where one slow request holds up a connection, a point-of-sale server on Ranch whose dead connections leave no room for new tills, a checkout slowed by telemetry handlers it never detaches, product pages waiting for Postgrex connections held through a payment call, a riak_core cluster with a member down and a hot partition, riak_dt wishlists whose actors pile up, and a Mix release with its own cookie |
| Erlang | [examples/erlang](examples/erlang) | a mailbox that never drains, an OTP application in a crash loop, a session store leaking atoms and ETS rows, a cluster with one bad node, a C NIF library that blocks a scheduler and leaks native memory, a shop that leaks sockets and external programs and fills a slow peer's socket, an orders service whose errors only its logs show, a node that runs out of memory and leaves a crash dump, two gen_servers that deadlock, report workers whose CPU goes to garbage collection, a fix deployed but never loaded, and a node flooding the link to another |
| Gleam | [examples/gleam](examples/gleam) | a mailbox that never drains, a supervised actor whose `let assert` panics in a loop, and a job runner leaking processes |
| LFE | [examples/lfe](examples/lfe) | a mailbox that never drains, an OTP application in a crash loop, and an index whose slices pin whole binaries |
| Sockets | [examples/sockets](examples/sockets) | An Erlang quotes service in Docker, with a request written in two pieces with Nagle on (41 ms a quote), an `{active, true}` collector flooded by its agent, and an export blocked by a slow reader with no send timeout |
| Nerves | [examples/nerves](examples/nerves) | A greenhouse controller set up as a Nerves device (RingLogger, nerves_ssh, distribution on loopback) on a 32-bit ARM VM in Docker, reached through an SSH tunnel: a humidity sensor driver in a crash loop whose cause was logged once at boot, and an uploader that waits for each acknowledgement while readings pile up |
| Container | [examples/container](examples/container) | An Erlang service in Docker limited to one CPU and 256 MB, with 8 schedulers and busy-waiting from the machine it used to run on: throttled by the kernel, and near its memory limit |
| RabbitMQ | [examples/rabbitmq](examples/rabbitmq) | RabbitMQ in Docker, with an order worker that has no prefetch limit, a queue nobody consumes any more, and a memory alarm that blocks every publisher |
| EMQX | [examples/emqx](examples/emqx) | EMQX in Docker, with a dashboard client that never acknowledges its messages and two devices sharing one client id |
| ejabberd | [examples/ejabberd](examples/ejabberd) | ejabberd in Docker, with a logger bot that reads slowly, its message archive on Mnesia, and a support account whose offline queue is full |

[examples/books](examples/books) has six "Plausible but wrong" examples
from the books Learning Erlang from Claude and Learning Elixir from Claude,
in Erlang and Elixir; [docs/plausible-but-wrong.md](docs/plausible-but-wrong.md)
shows what an agent found on each, and [talks/plausible-but-wrong.pptx](talks/plausible-but-wrong.pptx)
is a 7-minute talk about it, with speaker notes.

Point Claude Code at one without saying what's wrong:

> shop_ex@yourhost is getting slower and using more memory; find out why.

Headless Claude Code sessions, given only a prompt like that and no
source, found each kind of bug: the crash loop's cause, file and line
from `diagnose` alone; the cluster's bad node through `cluster`, pointed
at a healthy one; the atom leak, the process leak and the pinned binaries
through `diagnose`. CI smoke-tests the release against the shop demo in
each language.

## Testing

```sh
mix test
```

The tests start real target nodes with OTP's `peer` module and connect to
them over distribution as hidden nodes, exactly as against a live system:
connection and name modes, reconnects, recon injection, every check,
snapshots, both tracing backends, and the tools' JSON output. Fixture code
for the targets is in `test/support/fixtures.ex`. Tests tagged `old_otp`
need a node running an older OTP release, which the Docker recipe below
provides; see `test/otp_debug_mcp/old_otp_test.exs`. Tests tagged
`new_otp` need one running a newer release than the tool's, in the same
way; see `test/otp_debug_mcp/new_otp_test.exs`. The tests run a Yaws
server too, fetched from GitHub, whose build compiles a PAM driver: on
Debian and Ubuntu, install `libpam0g-dev` first. The Postgrex tests
start a throwaway PostgreSQL, with `initdb` and `pg_ctl` from the PATH
or `/usr/lib/postgresql/*/bin`; without them they're skipped. The EMQX
tests need an EMQX node, given by `EMQX_NODE` and `EMQX_COOKIE` (see
`test/otp_debug_mcp/emqx_test.exs`; CI runs one in Docker), and the
ejabberd tests an ejabberd node, given by `EJABBERD_NODE` and
`EJABBERD_COOKIE` (see `test/otp_debug_mcp/ejabberd_test.exs`; CI runs
one in Docker too), and the RabbitMQ tests a RabbitMQ node, given by
`RABBITMQ_NODE` and `RABBITMQ_COOKIE` (see
`test/otp_debug_mcp/rabbitmq_test.exs`; CI runs one in Docker).

The whole suite also runs over TLS distribution, peers included, which
adds a test that the target sees the connection as TLS:

```sh
CONF=$(scripts/tls_dist_certs.sh /tmp/tls)
ERL_FLAGS="-proto_dist inet_tls -ssl_dist_optfile $CONF" mix test
```

CI (`.github/workflows/ci.yml`) runs the tests on OTP 27 and 28, again
over TLS distribution, the `old_otp` tests against an OTP 26 container,
the `new_otp` tests against an OTP 29 one, and the smoke test below
against the built release.

`scripts/mcp_smoke.py` is an end-to-end check that drives the release over
MCP stdio the way a client does, against a demo node with a real bug:

```sh
examples/elixir/run.sh shop
python3 scripts/mcp_smoke.py \
  _build/prod/rel/otp_debug_mcp/bin/otp_debug_mcp "shop_ex@$(hostname -s)" Shop.PriceCache
```

It fails on any non-JSON line on stdout, a tool error, an empty trace, or
an exit status other than 0 when stdin closes.

`scripts/mcp_call.py` runs an arbitrary sequence of tool calls, with shell
steps in between, e.g. to restart the target. Against the Elixir release
demo, which has its own cookie:

```sh
examples/elixir/run.sh release
REL=examples/elixir/demo_shop/_build/prod/rel/demo_shop
python3 scripts/mcp_call.py _build/prod/rel/otp_debug_mcp/bin/otp_debug_mcp "[
  [\"connect\", {\"node\": \"demo_shop@$(hostname -s)\", \"cookie\": \"$(cat $REL/releases/COOKIE)\"}],
  [\"supervision_tree\", {\"app\": \"demo_shop\"}],
  [\"shell\", \"$REL/bin/demo_shop stop; sleep 2; $REL/bin/demo_shop daemon; sleep 4\"],
  [\"run_check\", {\"check\": \"top_reductions\"}]
]"
```

Verified so far: every tool through MCP stdio; shortnames, longnames (IP and
FQDN) and switching between them in one session; Mix release cookies;
reconnect after a target restart; targets with their own recon (including
an old one missing functions) keep their running recon sessions across
repeat connects and checks; on OTP 28, `trace_calls` traces the same
function as an operator's `recon_trace` session without disturbing it; on
an OTP 26 target, recon is compiled on the target and every check works,
and `trace_calls` refuses while `dbg` is tracing unless forced; the whole
test suite over TLS distribution; a target on another Mac over the local
network (OTP 29, newer than the tool's OTP 28), reached by IP with a fixed
distribution port, where the smoke test and every tool passed and the
target saw the tool only as a hidden node; and, between the same two Macs,
both recipes in [docs/production.md](docs/production.md): an SSH tunnel to
a target listening only on loopback, and TLS distribution, which refused
plain-TCP connections and certificates from another CA.

`scripts/recon_target.exs` is a target with its own recon and an
operator's recon_trace session open, logging once a second whether it's
still alive, for checking the tool never disturbs it:

```sh
STATUS_FILE=/tmp/status.log elixir --sname rt -pa _build/prod/lib/recon/ebin \
  --no-halt scripts/recon_target.exs &
python3 scripts/mcp_call.py _build/prod/rel/otp_debug_mcp/bin/otp_debug_mcp "[
  [\"connect\", {\"node\": \"rt@$(hostname -s)\"}], [\"diagnose\", {}],
  [\"connect\", {\"node\": \"rt@$(hostname -s)\"}]
]"
tail -1 /tmp/status.log
```

The last line should read `operator_trace=alive`.

An older OTP release runs best in Docker. Distribution through a published
port works without epmd: the target listens on a fixed port, and the tool
connects to that port without listening itself:

```sh
docker run -d --rm --name otp26 -p 9100:9100 --cpus=1 erlang:26-slim \
  erl +S 4:4 -noinput -name old@127.0.0.1 -setcookie testcookie -erl_epmd_port 9100 \
  -eval 'spawn(fun() -> timer:apply_interval(100, queue, new, []), receive after infinity -> ok end end).'
ERL_FLAGS="-erl_epmd_port 9100" python3 scripts/mcp_call.py \
  _build/prod/rel/otp_debug_mcp/bin/otp_debug_mcp '[
  ["connect", {"node": "old@127.0.0.1", "cookie": "testcookie"}],
  ["diagnose", {}],
  ["trace_calls", {"module": "queue", "function": "new", "max_events": 4}]
]'
```

### Blind sessions

The walkthroughs are also a regression suite: `scripts/blind_eval.py`
runs each one as it was recorded. It starts the demo, gives a headless
`claude -p` session, in an empty directory, only the symptom and the
otp-debug tools, stops the demo, and checks that the session's
conclusion names the cause (the patterns in `test/blind/cases.json`). A
session none of whose otp-debug calls succeeded fails whatever it
answered, since one that couldn't connect tends to repeat the symptom's
words. The `healthy` case runs a node with nothing wrong: it passes when
the session says so, and fails when it claims a cause. The `spike` case
starts a flight recorder on a node before an incident that passes on its
own, and asks the session about it afterwards: it passes only if the
session read the recording with `history`, since the cause can also be
inferred, less exactly, from the node's counters.
It needs the Claude Code CLI, logged in, and costs what the sessions do;
it isn't part of CI.

```sh
python3 scripts/blind_eval.py --list                    # the cases
python3 scripts/blind_eval.py --build --skip docker,postgres
python3 scripts/blind_eval.py --cases inventory,ranch   # some of them
```

Transcripts, each session's answer and a report (`report.md`,
`report.json`: pass or fail, time, tool calls, what was missing) go to
`blind-results/<time>/`. A change to a tool that makes an agent's job
harder shows there as a failure, or as more tool calls and time.

## Releasing

1. Set the new version in `mix.exs` and in the `Dockerfile`'s `ARG VSN`,
   and add a `## <version>` section for it at the top of `CHANGELOG.md`.
2. Commit, then tag and push: `git tag v<version> && git push origin v<version>`.

The [Release workflow](.github/workflows/release.yml) builds and
smoke-tests each platform's archive, checks the tag matches `mix.exs`, and
publishes the GitHub release with the changelog section as its notes.
Then the [Image workflow](.github/workflows/image.yml) builds the Docker
image from the published Linux archives, for amd64 and arm64,
smoke-tests it against a node in another container, and pushes it to
`ghcr.io/ayarodionov/otp_debug_mcp` as `<version>` and `latest`. Run the
Release workflow by hand (`gh workflow run Release`) to build and test
without publishing, and the Image workflow
(`gh workflow run Image -f version=<version>`) to build an earlier
release's image.

## Status / TODO

Open items:

- [ ] Targets on an older OTP release than the tool, without the `compiler`
      application (common in slim rebar3 releases), get no recon: ship recon
      precompiled for older releases
- [ ] trace_calls on OTP 26 and earlier still goes through recon_trace, which
      ends other tracing (with permission): a small tracer of our own
