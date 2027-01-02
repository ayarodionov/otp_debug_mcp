Title: AI-assisted debugging of running Erlang and Elixir nodes: otp_debug_mcp 0.18

Category: News › News & Updates
Tags: ai, claude, debugging, library-update, liveview, observability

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

**New in 0.18: from a slow button in the browser to its code**

With `debug_attributes: true`, which new Phoenix apps have in `config/dev.exs`, LiveView puts the pid of a page's process into the page, as `data-phx-pid`:

```html
<div data-phx-main data-phx-pid="#PID<0.660.0>" ...>
  <!-- <LiveShopWeb.OrdersLive.render> lib/live_shop_web/orders_live.ex:23 (live_shop) -->
  <button data-phx-loc="26" phx-click="refresh">Refresh</button>
```

So "this page is slow" becomes "this process is slow". Give the agent that pid, and it can trace that one page and leave the other open tabs out. In the demo, `trace_calls` shows `handle_event("refresh", ...)` taking 402 ms, and `module_code` shows the call it waits for.

LiveView's JavaScript sets the pid once the page connects, so look in the browser's inspector, not in "view source".

`phoenix` now reports whether these annotations are on. It warns if they're on in what looks like production, where visitors would see pids, file names and line numbers. [Walkthrough 38](https://github.com/ayarodionov/otp_debug_mcp/blob/main/docs/walkthroughs.md#38-from-a-slow-button-in-the-browser-to-its-code) has every step.

**Also recent, from 0.17**

`hologram`, for [Hologram](https://hologram.page) apps, shows which open tabs' update streams are falling behind, and about how long until the VM kills them at Hologram's 8 MB heap cap. To users, that kill looks like a page that freezes, then jumps (walkthrough 37).

**Try it**

Run `examples/elixir/run.sh shop` from a checkout, then ask the agent why the node is slow. For the LiveView example above, run `examples/elixir/run.sh live` and open http://localhost:4050/. [docs/walkthroughs.md](https://github.com/ayarodionov/otp_debug_mcp/blob/main/docs/walkthroughs.md) has 38 walkthroughs, from leaking binaries to deadlocks and slow LiveView pages. Releases include macOS and Linux builds and a Docker image: https://github.com/ayarodionov/otp_debug_mcp/releases/tag/v0.18.0. It's tested on OTP 26 to 29 and Elixir 1.19 and 1.20. The README now also [compares it with Voyager and observer_cli](https://github.com/ayarodionov/otp_debug_mcp#compared-with-voyager-and-observer_cli).

The [first thread](https://forum.elixirforum.com/t/otp-debug-mcp-let-an-ai-agent-debug-your-live-beam-nodes-safely/77138) has the background. Questions and feedback are welcome here or in [Discussions](https://github.com/ayarodionov/otp_debug_mcp/discussions). I'm especially interested in diagnoses it got wrong or missed; the repo has an issue form for those.
