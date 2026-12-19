Title: otp_debug_mcp - let an AI agent debug your running BEAM node

Tags: mcp, debugging, observability, ai

---

[otp_debug_mcp](https://github.com/ayarodionov/otp_debug_mcp) is an MCP server that lets an AI agent, such as Claude Code, Claude Desktop, Cursor or GitHub Copilot, connect to a **running** Erlang/Elixir node and debug it. It doesn't just hand the agent raw introspection calls. It encodes a diagnostic playbook in the spirit of recon and *Erlang in Anger*.

You describe the symptom as you would to a colleague, for example "`shop_ex@host` keeps getting slower and using more memory, find out why". The agent connects as a hidden node, runs `diagnose`, and drills into what it names: the process that can't keep up, the line it's stuck on, and who is flooding it.

**What's in it**

- `diagnose`, which looks at schedulers, memory, mailboxes, ETS, binaries, ports and more, and ranks the problems it finds, worst first.
- Tools to drill down: `process_info`, `call_latency`, `trace_calls` (kept small and time-limited), `profile`, `snapshot` diffs, `recent_errors`, `crash_dump`, and `history` from an in-node recorder.
- Tools for specific libraries: Phoenix, Bandit, Cowboy, Ranch, Postgrex, Mnesia, RabbitMQ, EMQX, ejabberd, Hologram and others.
- Built to be safe on a production node:
  - tracing has hard limits;
  - `remote_eval` is off by default;
  - loading a fix asks you to approve it first.

  It also works over TLS distribution, and on Nerves devices.

**Try it**

A checkout comes with demo nodes that each have a real bug. Run `examples/elixir/run.sh shop`, then ask Claude Code why the node is slow. [docs/walkthroughs.md](https://github.com/ayarodionov/otp_debug_mcp/blob/main/docs/walkthroughs.md) has 37 recorded sessions, from leaking binaries to deadlocks and slow Hologram tabs. Releases include builds for macOS and Linux, plus a Docker image.

Tested on OTP 26 to 29 and Elixir 1.19 and 1.20.

**Feedback**

I'll post releases in this thread. Questions, ideas and feedback are very welcome here or in the repo's [Discussions](https://github.com/ayarodionov/otp_debug_mcp/discussions). I'm especially interested in cases where it got the diagnosis wrong or missed something; there's an issue form for those. And if there's a library or server you'd like a tool for, tell me.
