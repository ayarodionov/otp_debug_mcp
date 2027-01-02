# Using it from other MCP clients

otp_debug_mcp is a standard MCP server over stdio, so any client that
runs local MCP servers can use it. This page covers Codex, Cursor, GitHub
Copilot and Claude Desktop; the README covers Claude Code.

Each client needs two things:

1. **The server**, registered by its full path:
   `~/.local/otp_debug_mcp/bin/otp_debug_mcp` for a downloaded release, or
   `_build/prod/rel/otp_debug_mcp/bin/otp_debug_mcp` in your checkout if you
   built it from source. JSON configs don't expand `~`, so write
   `/Users/you/...` or `/home/you/...`. The release bundles its own Erlang
   runtime, so it needs nothing on the `PATH`, which matters for apps
   started from the Dock or a desktop launcher.
2. **The playbook** in `skills/otp-debug/SKILL.md`: connect, `diagnose`
   first, drill in, confirm trends with snapshots, and the safety rules.
   It's at `~/.local/otp_debug_mcp/skills/otp-debug/SKILL.md` in a
   downloaded release, or `skills/otp-debug/SKILL.md` in your checkout.
   Claude Code and Codex read it as a skill; the other clients need it in their own
   instruction format, which the commands below produce. They set `skill`
   for a downloaded release; for a source build, point it at your
   checkout's copy instead.

The examples below use the downloaded release's paths. For a build from
source, put the full path of your checkout's
`_build/prod/rel/otp_debug_mcp/bin/otp_debug_mcp` in each `command`, and
set `skill` to its `skills/otp-debug/SKILL.md`.

These setups follow each client's documented configuration. The tool has
been tested end to end from Claude Code only; with Codex, its connection,
tools, skill and approval dialogs were tested, without a model.

- [Codex](#codex)
- [Cursor](#cursor)
- [GitHub Copilot](#github-copilot)
- [Claude Desktop](#claude-desktop)
- [In every client](#in-every-client)

## Codex

Use a local Codex session on a machine that can reach the node. The CLI,
IDE extension and desktop app on the same host share
[`~/.codex/config.toml`](https://developers.openai.com/codex/mcp/).
The MCP server provides the tools. The [skill](https://developers.openai.com/codex/skills/)
tells Codex how to use them. You can check each separately.

### Register the server and link the skill

For a [downloaded release](../README.md#download-a-release), set these
paths in a terminal:

```sh
root="$HOME/.local/otp_debug_mcp"
server="$root/bin/otp_debug_mcp"
skill_dir="$root/skills/otp-debug"
```

For a [source build](../README.md#build-from-source), run this instead
from the root of the checkout, after building the release:

```sh
server="$PWD/_build/prod/rel/otp_debug_mcp/bin/otp_debug_mcp"
skill_dir="$PWD/skills/otp-debug"
```

In the same terminal, check the version and register the server for all
projects. A source build runs the last release you built. If the version
is old, rebuild with `MIX_ENV=prod mix release`.

```sh
"$server" --version
codex mcp add otp-debug -- "$server" start
codex mcp get otp-debug
```

Check that `get` shows `enabled: true`, the executable you chose and
`args: start`.

Without the CLI, add the server in **Settings → MCP servers** in the
desktop app or the **MCP servers** menu in the IDE extension. Choose
STDIO, name it `otp-debug`, use the full path printed by `echo "$server"`
as the command and `start` as its argument. Save and restart the app or
extension.

For any of these clients, link the skill once so it follows upgrades.
For just one project, use its `.agents/skills` directory in both commands.

```sh
mkdir -p "$HOME/.agents/skills"
ln -s "$skill_dir" "$HOME/.agents/skills/"
```

### Check it in a session

Start a fresh `codex` session. In the CLI, look for `otp-debug` in both
`/mcp` (active servers) and `/skills` (playbooks). `codex mcp get` only
checks the saved configuration.

To try [walkthrough 2](walkthroughs.md#2-a-crash-loop-under-the-restart-limit),
run the payments demo in a second terminal from this checkout with Elixir
installed. Leave it running for ten seconds so the supervisor has a
history of restarts.

```sh
echo "payments_ex@$(hostname -s)"
env -u GATEWAY_URL elixir --sname payments_ex --no-halt examples/elixir/src/payments.exs
```

Use the node name printed above in this prompt:

> $otp-debug Payments fail intermittently on `payments_ex@yourhost`.
> Use only the otp-debug MCP tools. Connect, run diagnose and tell me
> which process fails, why, and how often. If the tools are unavailable,
> say so and stop.

Look for `connect` and `diagnose` in the session's tool calls. Expect
`Payments.Gateway` to crash on the port `443x` about once a second,
below the supervisor's limit of 15 restarts in 10 seconds. Stop the
demo with Ctrl+C twice in its terminal.

If the skill appears but the tools are missing, check the command path
with `codex mcp get otp-debug` and look for startup errors when Codex
opens. If `connect` runs but can't reach the demo, check the node name
with `epmd -names` and check the cookie.

### Cookies, timeouts and approvals

By default the server uses `~/.erlang.cookie`. For another cookie or
long calls, edit the existing entry in `~/.codex/config.toml`. Keep
your own command path.

```toml
[mcp_servers.otp-debug]
command = "/Users/you/.local/otp_debug_mcp/bin/otp_debug_mcp"
args = ["start"]
env_vars = ["OTP_DEBUG_MCP_COOKIE"]
tool_timeout_sec = 120
```

- `env_vars` forwards the cookie from the environment Codex starts in.
  Set it before launching Codex. An app opened from the Dock may lack
  your shell's variables. Keep the cookie out of chat and version control.
- `wait_for_problem` can wait 80 seconds, longer than the default
  60-second tool timeout.
- To [approve each step](../README.md#asking-before-every-step), add
  `env = { OTP_DEBUG_MCP_CONFIRM = "all" }` to the same entry and restart
  Codex. `load_module` always asks for approval. Both dialogs were tested
  with Codex 0.180.

### Docker and removal

For [a node in Docker](production.md#run-the-server-next-to-the-container),
pull the server image first so the download doesn't exceed Codex's
10-second startup timeout. With a downloaded release, use this in place
of the `codex mcp add` command above, replacing `myapp` with the container
name. The wrapper finds the node's name and cookie.

```sh
codex mcp add otp-debug --env OTP_DEBUG_DOCKER_CONTAINER=myapp \
  -- ~/.local/otp_debug_mcp/bin/otp-debug-docker
```

To remove the server, run `codex mcp remove otp-debug`. To remove the
skill link created above, run `unlink ~/.agents/skills/otp-debug`.

## Cursor

**The server**, in `~/.cursor/mcp.json` for every project, or
`.cursor/mcp.json` for one:

```json
{
  "mcpServers": {
    "otp-debug": {
      "command": "/Users/you/.local/otp_debug_mcp/bin/otp_debug_mcp",
      "args": ["start"],
      "env": { "OTP_DEBUG_MCP_COOKIE": "your-cookie" }
    }
  }
}
```

Leave out `env` if your targets use `~/.erlang.cookie`. Cursor Settings →
MCP should then list `otp-debug` with its tools.

**The playbook**, as a rule Cursor attaches when a request is about
debugging a node. In your project:

```sh
skill=~/.local/otp_debug_mcp/skills/otp-debug/SKILL.md
mkdir -p .cursor/rules
{ printf -- '---\ndescription: Debug a live Erlang, Elixir or Gleam node with the otp-debug MCP tools\nalwaysApply: false\n---\n'
  awk 'f >= 2; /^---$/ { f++ }' "$skill"; } > .cursor/rules/otp-debug.mdc
```

**Use it** in the chat, in Agent mode:

> Connect to myapp@127.0.0.1 and find out why memory keeps growing.

## GitHub Copilot

### In VS Code

**The server**, in `.vscode/mcp.json` (or with **MCP: Add Server** from the
command palette). VS Code can ask for the cookie and keep it out of the
file:

```json
{
  "inputs": [
    {
      "type": "promptString",
      "id": "otp-cookie",
      "description": "Erlang cookie of the target nodes",
      "password": true
    }
  ],
  "servers": {
    "otp-debug": {
      "type": "stdio",
      "command": "/Users/you/.local/otp_debug_mcp/bin/otp_debug_mcp",
      "args": ["start"],
      "env": { "OTP_DEBUG_MCP_COOKIE": "${input:otp-cookie}" }
    }
  }
}
```

**The playbook**, as Copilot instructions. In your project:

```sh
skill=~/.local/otp_debug_mcp/skills/otp-debug/SKILL.md
mkdir -p .github/instructions
{ printf -- '---\napplyTo: "**"\n---\n'
  awk 'f >= 2; /^---$/ { f++ }' "$skill"; } > .github/instructions/otp-debug.instructions.md
```

**Use it** in Copilot Chat, in Agent mode, with the `otp-debug` tools
enabled in the tools picker.

### Copilot CLI

Add the server with `/mcp add`: the same command, the argument `start`,
and `OTP_DEBUG_MCP_COOKIE` in its environment if you need it.

### Not the Copilot coding agent

The coding agent on github.com runs in GitHub's cloud, so it can't reach
nodes on your machine or network. Use agent mode in your editor or the
CLI, which run the server locally.

## Claude Desktop

**The server**, in `claude_desktop_config.json` (on macOS in
`~/Library/Application Support/Claude/`; Settings → Developer → Edit
Config opens it):

```json
{
  "mcpServers": {
    "otp-debug": {
      "command": "/Users/you/.local/otp_debug_mcp/bin/otp_debug_mcp",
      "args": ["start"],
      "env": { "OTP_DEBUG_MCP_COOKIE": "your-cookie" }
    }
  }
}
```

Restart Claude Desktop after editing it. **The playbook**: add the body
of `SKILL.md` to a project's instructions, or upload the `otp-debug`
directory as a skill if your plan has skills.

## In every client

- **Approvals.** Clients ask before each tool call unless you allow a
  tool. Allowing the read-only ones (`diagnose`, `run_check`,
  `process_info`, `port_info`, `supervision_tree`, `snapshot`, `cluster`,
  `module_code`, `crash_dump`, and `recent_errors` and `telemetry`, which
  add a handler only while they listen) saves clicks; keep `trace_calls`,
  `trace_port` and `profile` on ask for production nodes.
- **To approve every step,** start the server with
  `OTP_DEBUG_MCP_CONFIRM=all` (or `changes`, for only the steps that do
  something on the node) in its `env`: each step then asks you in a
  dialog, saying what it does there, before it runs. Like `load_module`'s,
  it needs MCP 2026-07-28 form elicitation; a client without it gets a
  refusal and nothing runs. To change it, edit the `env` block and
  restart or reconnect the server: it can't be changed while the server
  runs. See the [README](../README.md#asking-before-every-step).
- **`load_module` asks you to approve each load** in a dialog, using MCP
  2026-07-28 form elicitation. A client that can't do that gets a
  refusal, and nothing is loaded; the refusal says which MCP version the
  client speaks. Claude Code and Codex can; check your client's release notes for
  MCP 2026-07-28 and elicitation support. Until then, load a fix by hand:
  copy the .beam onto the node's code path and run `l(Module)` in a
  remote shell.
- **`remote_eval` stays off** (the default) unless it's a development node:
  it's enabled only by `OTP_DEBUG_MCP_ALLOW_EVAL=true` in the server's
  environment.
- **Long calls.** `trace_calls` can run up to 60 seconds and `diagnose`
  a few. If a client gives up on long tool calls, ask for shorter traces
  (`duration_ms`).
- **Production.** [production.md](production.md) applies as it is: the
  cookie in `OTP_DEBUG_MCP_COOKIE`, TLS distribution and tunnels through
  `ERL_FLAGS` in the same `env` block. And tool output goes to whichever AI
  provider the client uses.
