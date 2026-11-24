# Tutorial and best practices

A short path from installing otp-debug to using it well. The
[README](../README.md) is the reference, [scenarios.md](scenarios.md)
has an example for each kind of problem, and
[walkthroughs.md](walkthroughs.md) has whole recorded sessions.

## 1. Install it and check it's there

Follow [Install with Claude Code](../README.md#install-with-claude-code):
one command downloads, verifies and registers the server and installs its
skill. Restart Claude Code, then:

- `/mcp` lists `otp-debug` as connected;
- `/mcp__otp-debug__help` explains what it can do, with an example
  question for each situation;
- in a terminal, `otp_debug_mcp --version` prints the version, and
  `--help` the settings.

## 2. Your first session, on a demo node

From a checkout of this repository (it needs Elixir; the Erlang demos
need only Erlang):

```sh
examples/elixir/run.sh shop        # or: examples/erlang/run.sh shop
```

Give it a minute to get into trouble, then tell Claude Code what you'd
tell a colleague:

> shop_ex@yourhost keeps getting slower and using more memory. Find out why.

(`yourhost` is your short host name, `hostname -s`; for the Erlang demo
the node is `shop_erl@yourhost`.)

Watch what it does. It connects, runs `diagnose`, and reads the
conclusions. Then it drills into what they name, with `process_info`
on the process or `module_code` for the code it's stuck in, and answers
with the cause, the evidence and a fix. That takes half a minute and a
handful of tool calls.

Stop the demo with `examples/elixir/run.sh stop`. Other demos are listed
in [Demo targets](../README.md#demo-targets). `catalog` is a healthy
node, a good test that the agent says so rather than inventing a
problem.

## 3. Your own node

Give the node's full name, as `node()` prints it on the node:

> Connect to `payments@10.0.4.17` and find out why requests time out
> since this morning's deploy.

The cookie comes from, in order:

1. the `cookie` you give;
2. `OTP_DEBUG_MCP_COOKIE` in the server's environment;
3. `~/.erlang.cookie`.

A Mix release has its own cookie (`releases/COOKIE` or
`RELEASE_COOKIE`). For anything but your laptop, put the cookie in the
environment, not the chat:

```sh
claude mcp add otp-debug --scope user -e OTP_DEBUG_MCP_COOKIE=... -- "$server" start
```

For a node behind a firewall, on loopback only, in Docker or Kubernetes,
or with TLS distribution, see [production.md](production.md).

## 4. Problems that come and go

If the problem is gone by the time you look, record it next time.

- **Before the incident:** "Start a flight recorder on payments@prod-2
  for 8 hours." `record` leaves a small process there that samples the
  node every 10 s, whether or not you're connected. It keeps the newest
  hour by default and up to 4 hours with `keep_minutes`.
- **After it:** "What happened on payments@prod-2 around 14:00?"
  `history` tells what rose and fell, from when to when, and which
  process or table held it.
- **While waiting for it:** `/mcp__otp-debug__watch payments@prod-2 120`
  starts a recorder and waits with `wait_for_problem`. When a new problem
  shows, the agent investigates it while it's happening.

The recorder is lost if the node restarts. It exits by itself a day
after it stops recording. To end it early, ask the agent to stop it.

## 5. Trying a fix

Compile the fix as usual and ask:

> I've fixed `payments_gateway.erl` and compiled it. Load it onto
> payments@staging and check that the crashes stop.

`load_module` always asks you first, showing the md5 of the new code and
of the code running now. The load lasts until the node restarts, so it
is a test, not a deploy. `load_module(revert: ...)` goes back.

## Best practices

**Asking**

- **Describe the symptom, not the tools.** "Slower every hour since
  Tuesday's deploy" gives the agent more to go on than "run
  message_queues". Say when it started, what changed then, and what you
  already ruled out.
- **Run Claude Code in the app's repository.** The agent can then trace
  what it finds on the node to the line in your source, not only to the
  running code (`module_code`).
- **Ask for evidence, and for what wasn't checked.** A good answer names
  the measurement behind each claim. If one doesn't, ask what showed it.
  For a leak, ask for a `snapshot` taken, then diffed a few minutes later:
  one reading isn't a trend.
- **Let it say nothing is wrong.** If the node looks healthy now, that's
  an answer. Ask for a recorder rather than pushing for a cause.

**Timing**

- **Look while it's happening, or record it.** After a restart the
  evidence is gone: `connect` says when a node started less than ten
  minutes ago. Start a recorder before a deploy, a load test or a night
  that tends to go wrong.
- **A node that died** leaves `erl_crash.dump`: `crash_dump` reads it
  with no connection needed.
- **In a cluster,** name one node and ask which one is different:
  `cluster` compares them all.

**Production**

- **Start read-only** (`OTP_DEBUG_MCP_READ_ONLY=true`). Every step that
  would change the node is refused, and `diagnose` runs in its reading
  form. Move to `OTP_DEBUG_MCP_CONFIRM=changes` when you need tracing or
  a recorder: you approve each such step in a dialog.
- **Keep the audit log on** (it is by default, in
  `~/.local/state/otp_debug_mcp/audit.jsonl`). It says what was run on
  which node, with which arguments, and what came of it.
- **Leave `remote_eval` off** (`OTP_DEBUG_MCP_ALLOW_EVAL` unset). The
  tools cover what an investigation needs without arbitrary code.
- **Prefer `quick` diagnose on a busy node.** A full one garbage-collects
  every process and briefly turns on microstate accounting and tracing;
  `quick` only reads.
- **Load fixes on staging first,** and deploy them properly after: a hot
  load is gone at the next restart.
- **Cookies stay out of the chat,** in `OTP_DEBUG_MCP_COOKIE`.

[scenarios.md](scenarios.md#before-pointing-it-at-production) has the
full checklist for production.
