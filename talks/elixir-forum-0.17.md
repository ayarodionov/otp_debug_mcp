Title: otp_debug_mcp 0.17 - AI-assisted debugging of running Erlang and Elixir nodes

Category: News › News & Updates
Tags: ai, claude, debugging, hologram, library-update, observability

---

[otp_debug_mcp](https://github.com/ayarodionov/otp_debug_mcp) is an MCP server that lets an AI agent, such as Claude Code, Claude Desktop, Cursor or GitHub Copilot, debug a **running** Erlang/Elixir node. It connects as a hidden node, so the node needs no changes. Rather than handing the agent raw introspection calls, it encodes a diagnostic playbook in the spirit of recon and *Erlang in Anger*.

You describe the symptom as you would to a colleague: "`shop_ex@host` keeps getting slower and using more memory, find out why". The agent runs `diagnose`, which ranks what it finds, worst first. Then it drills into what `diagnose` named, down to the process that can't keep up, the line it's stuck on, and who is flooding it.

**What's in it**

- `diagnose` checks schedulers, memory, mailboxes, ETS, binaries, ports and more.
- Tools for drilling down:
  - `process_info` and `call_latency`;
  - `trace_calls` and `profile`, both kept small;
  - `snapshot` diffs;
  - `recent_errors`;
  - `crash_dump` for a node that already died;
  - `history` from an in-node recorder, for problems that come and go.
- Tools for specific libraries: Phoenix, Bandit, Cowboy, Ranch, Postgrex, Mnesia, RabbitMQ, EMQX, ejabberd, Hologram and more.
- Made for production nodes:
  - tracing has hard limits;
  - `remote_eval` is off by default;
  - loading a fix asks you first.

  It works over TLS distribution, and on Nerves devices.

**New in 0.17**

`hologram`, for [Hologram](https://hologram.page) apps. Each open tab gets its live updates through a stream on the server. The tool shows which streams are falling behind, how close each is to the 8 MB heap cap Hologram puts on it, and about how long until the VM kills it. To users, that kill looks like a page that freezes, then jumps. Walkthrough 37 has a demo of it.

**Try it**

Run `examples/elixir/run.sh shop` from a checkout, then ask the agent why the node is slow. [docs/walkthroughs.md](https://github.com/ayarodionov/otp_debug_mcp/blob/main/docs/walkthroughs.md) has 37 recorded sessions, from leaking binaries to deadlocks and slow Hologram tabs. Releases include macOS and Linux builds and a Docker image: https://github.com/ayarodionov/otp_debug_mcp/releases/tag/v0.17.1. It's tested on OTP 26 to 29 and Elixir 1.19 and 1.20.

The [first thread](https://forum.elixirforum.com/t/otp-debug-mcp-let-an-ai-agent-debug-your-live-beam-nodes-safely/77138) has the background. Questions and feedback are welcome here or in [Discussions](https://github.com/ayarodionov/otp_debug_mcp/discussions). I'm especially interested in diagnoses it got wrong or missed; the repo has an issue form for those.
