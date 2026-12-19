**otp_debug_mcp 0.17.1: debugging Hologram apps**

[otp_debug_mcp](https://github.com/ayarodionov/otp_debug_mcp) is an MCP server that lets an AI assistant such as Claude Code debug a running BEAM node: it connects as a hidden node, measures, and doesn't change anything unless you approve it. 0.17.0 and 0.17.1 add a tool for [Hologram](https://hologram.page) apps.

**The `hologram` tool**

A Hologram page gets live updates through a server-sent event stream, one process per open tab. Hologram caps each stream's heap (`max_heap_size`, 8 MB, `kill: true`), so a tab that can't keep up doesn't take the node down; instead its stream is killed and it reconnects. To the user, the page freezes for a while and then jumps. `diagnose` doesn't flag this, since each stream is only a few MB.

`hologram` watches the streams for a few seconds and reports:

- the streams that are behind: broadcasts waiting, how fast that grows, the heap against Hologram's cap, and about how long until it's reached;
- the streams closed during the window, and whether they were behind;
- the channels most streams bind, the subscription registry, Hologram.PubSub's topics, and sync sessions.

`recent_errors` now names a process killed at its `max_heap_size` as such, with its cap and heap.

**A demo and a walkthrough**

`examples/elixir/run.sh holo` starts a small Hologram 0.13 app on Bandit: a sale page whose whole stock list (60 products, about 6 KB) is broadcast ten times a second. The node also simulates 48 tabs, which load the page and open its stream as Hologram's client does. 40 are on fast connections, and 8 are "phones" that read 8–24 KB/s, slower than the feed's 60 KB/s.

[Walkthrough 37](https://github.com/ayarodionov/otp_debug_mcp/blob/main/docs/walkthroughs.md#37-hologram-a-sale-page-that-phones-cant-keep-up-with) is a real headless session on it, given only the symptom ("stock counts freeze on phones, then jump") and the otp-debug tools. In 77 seconds it went `diagnose` (all ok) → `hologram` (5 of 48 streams behind, one at 27% of the cap) → `process_info` → `recent_errors` (6 streams killed at the cap) → `trace_calls` → `module_code`. It then suggested broadcasting once a second and sending only the counts that changed, about 2–3 KB/s per tab.

**A correction in 0.17.1**

0.17.0 said that a stream blocked writing to a client that reads nothing goes past the cap unkilled, because the VM checks `max_heap_size` only at garbage collection. That's true only if the socket has no send timeout. Bandit's sockets have Thousand Island's default `send_timeout` of 30 s. In the demo, a stream blocked on a tab that read nothing was closed after 30 s, with its heap at 45% of the cap. `hologram` now reads the socket's `send_timeout` and says which of the two will end the stream.

**Something noticed along the way**

A Hologram app on Bandit is slow to stop while tabs are open. The SSE loop doesn't end on its parent's shutdown, so Bandit waits its `shutdown_timeout` (15 s) for each open stream in turn. That's why the demo's stop script halts the node.

Release: https://github.com/ayarodionov/otp_debug_mcp/releases/tag/v0.17.1 (macOS arm64 and Linux x86_64/arm64 builds, and a Docker image). Feedback welcome, especially from anyone running Hologram in production.
