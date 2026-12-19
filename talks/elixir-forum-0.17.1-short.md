**otp_debug_mcp 0.17.1: debugging Hologram apps**

[otp_debug_mcp](https://github.com/ayarodionov/otp_debug_mcp) is an MCP server that lets an AI assistant such as Claude Code debug a running BEAM node. It connects as a hidden node, and its tools only measure.

The new `hologram` tool is for [Hologram](https://hologram.page) apps. Each open tab's live updates come through its own server-side stream, and the tool shows which streams are falling behind: the broadcasts waiting, the heap against the 8 MB cap Hologram puts on a stream, and about how long until the VM kills it. To users, that kill looks like a page that freezes, then jumps. `diagnose` misses it, because each stream is small.

To try it, `examples/elixir/run.sh holo` starts a demo: a Hologram sale page that broadcasts its whole stock list ten times a second to 48 simulated tabs, 8 of them on slow phones. [Walkthrough 37](https://github.com/ayarodionov/otp_debug_mcp/blob/main/docs/walkthroughs.md#37-hologram-a-sale-page-that-phones-cant-keep-up-with) is a real session on it, from the symptom to the cause and a fix in 77 seconds.

Release: https://github.com/ayarodionov/otp_debug_mcp/releases/tag/v0.17.1. Feedback welcome, especially from people running Hologram in production.
