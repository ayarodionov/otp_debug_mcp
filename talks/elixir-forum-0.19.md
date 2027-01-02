Title: AI-assisted debugging of running Erlang and Elixir nodes: otp_debug_mcp 0.19

Category: News › News & Updates
Tags: ai, claude, debugging, docker, library-update, observability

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

**New in 0.19: when will it hit the limit?**

"Atoms are growing" doesn't say whether to act tonight or next week. `snapshot` diffs and the recorder's `history` now say when atoms, processes, ports or a container's memory reach their limit at the rate they grow. From a test container made to leak both:

> At the rate of these 35 s (971 a second), the atom table is full in about 17 min: 46,615 of 1,048,576 now (4%). The VM then crashes; atoms are never freed, so only stopping what creates them helps.

`history` says it only of growth that is steady and still going on, and neither looks far beyond the time it watched. A `snapshot` diff has just two readings, so confirm it with a second one.

**Is this the code the node runs?**

An agent reading your checkout can explain a bug in code that was never deployed. `source_check` compares the checkout with the modules loaded on the node: compiled code against your local builds, and the line each function starts on. The second needs no build, and works with stripped releases. It lists the functions that differ, and says when it can't tell.

It has a limit: without an up-to-date local build, it can't see an edit that moves no function. Checking LiveView 1.2.13 on a node against the 1.2.18 source, it flagged 17 of the 25 modules whose files had changed, and none of the 39 whose files hadn't.

**Nodes in Docker, without looking up the name and cookie**

```sh
claude mcp add otp-debug --scope local \
  -e OTP_DEBUG_DOCKER_CONTAINER=myapp \
  -- ~/.local/otp_debug_mcp/bin/otp-debug-docker
```

`otp-debug-docker` finds the node's name and cookie in the container and runs the server beside it. The app needs no changes and publishes no ports, and the cookie stays out of the conversation. I tried it with plain Erlang nodes, a Mix release, RabbitMQ, EMQX and ejabberd. Nodes that use TLS distribution still need [setting up by hand](https://github.com/ayarodionov/otp_debug_mcp/blob/main/docs/production.md#tls-distribution).

**Also recent, from 0.18**

With LiveView's `debug_attributes` on, an open page carries its process's pid, in `data-phx-pid`. Give it to the agent, and it traces that one page, from a slow button to the code behind it ([walkthrough 38](https://github.com/ayarodionov/otp_debug_mcp/blob/main/docs/walkthroughs.md#38-from-a-slow-button-in-the-browser-to-its-code)).

**Try it**

Run `examples/elixir/run.sh shop` from a checkout, then ask the agent why the node is slow. For the LiveView example, run `examples/elixir/run.sh live` and open http://localhost:4050/. [docs/walkthroughs.md](https://github.com/ayarodionov/otp_debug_mcp/blob/main/docs/walkthroughs.md) has 38 walkthroughs, from leaking binaries to deadlocks and slow LiveView pages. Releases include macOS and Linux builds and a Docker image: https://github.com/ayarodionov/otp_debug_mcp/releases/tag/v0.19.0. It's tested on OTP 26 to 29 and Elixir 1.19 and 1.20. The README [compares it with Voyager and observer_cli](https://github.com/ayarodionov/otp_debug_mcp#compared-with-voyager-and-observer_cli).

The [first thread](https://forum.elixirforum.com/t/otp-debug-mcp-let-an-ai-agent-debug-your-live-beam-nodes-safely/77138) has the background. Questions and feedback are welcome here or in [Discussions](https://github.com/ayarodionov/otp_debug_mcp/discussions). I'm especially interested in diagnoses it got wrong or missed; the repo has an issue form for those.
