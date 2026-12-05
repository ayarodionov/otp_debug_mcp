# ElixirConf EU 2027 talk proposal (20 minutes)

ElixirConf EU 2027 is on 22–23 April 2027 in Lisbon, and online too. The
call for talks closes on 15 December 2026 at 23:59 CET; submit before
22:59 UTC to be safe. Proposals are sent on Sessionize, at
https://sessionize.com/elixirconf-eu-2027/. The slots are 20 and 40
minutes, both including optional Q&A. This proposal is for the 20-minute
slot.

The call asks for "title, abstract, level and a short bio". It looks for
"talks that are technically deep, practical and focused on robust,
maintainable, concurrent and distributed systems". Speakers hear back by
15 January 2027.

## Title

Debugging a live Elixir node with an AI agent: what it needed to know

Alternative: From "it's getting slower" to the line of code: an AI agent
on a live BEAM node

## Abstract

907 characters, within Sessionize's 300–1200. Each paragraph is on one
line, so it pastes as it is.

Ask an AI agent why a production node is slow, give it a shell, and it will guess. Give it a remote console, and it can take the node down.

otp_debug_mcp is an open source MCP server, written in Elixir, that lets an agent like Claude Code attach to a live node as a hidden node, with no changes to the app. Instead of a console, the agent gets procedures in the spirit of recon: a diagnose that returns conclusions, not raw numbers; tracing with hard limits; and a flight recorder for what happened before anyone looked. It knows the stack too: Phoenix and LiveView, Bandit, Cowboy, Ranch, Postgrex, Mnesia, telemetry, RabbitMQ, EMQX, ejabberd and riak_core.

In 20 minutes: a live session from a one-line symptom to the line of code, what the runtime hides from a naive look, how to let an agent near production safely, and how blind sessions, where the agent gets only the symptom, became its test suite.

## Key takeaways

1. An AI agent can debug a live Elixir node safely, if it gets procedures rather than a shell: it attaches as a hidden node, nothing changes in the app, and read-only mode, approvals and an audit log keep it in bounds.
2. What a careful human checks without thinking has to be made explicit: a mailbox's growth rate and who fills it, not its length; a LiveView's assigns, not its memory; the container's CPU quota, not the scheduler count.
3. Record before the incident: a flight recorder on the node answers "what happened at 3 a.m." when the problem is gone by the time you look.
4. Test an agent's tools the way you'd test a colleague: give it only the symptom on a node with a known bug, and check that it names the cause. Those blind sessions caught mistakes no unit test did.
5. You can try it on your own system the same day: releases, a Docker image, demo nodes with real bugs, and a tutorial.

## Target audience

Elixir and Erlang developers and operators who run BEAM systems in production, or will: people who have been paged for a node that got slow or kept growing, and debugged it with observer, recon or a remote console. Also teams wondering whether to let an AI agent near a production system, and what it would take to do so safely. Knowing what a process, a mailbox and a supervisor are is enough; no AI or machine-learning background is needed.

## Three words

Live, safe, diagnosis

## Questions I'd like to be asked at the Q&A

For the form:

1. What does the agent get wrong, and how do you catch it?
2. What leaves my network: what does the AI provider see of my node?
3. Would you point it at your own production systems, and with which settings?
4. Can I use it without Claude Code, or without an AI agent at all?
5. How do you add a check for a problem it doesn't know yet?

Answers to have ready (not for the form):

1. It can over-claim from one sample, and it can't see past the node: the network, the OS, the database's own side. And it believes what the tools show it. On ejabberd, a mailbox check would say a client connection was fine: 3 messages in its mailbox, while 16,286 waited in the queue ejabberd's p1_server keeps on the heap. The ejabberd tool now reads that queue. So `diagnose` says only what a check measured, answers end with what wasn't verified, and a blind case is added for every mistake found.
2. Tool output goes to the provider: process state, traced arguments, ETS rows, log lines. `diagnose`'s mailbox check counts messages by shape, never content, and the cookie can stay in the environment. With secrets in process state, use read-only mode and keep `process_info`'s state off.
3. Yes: read-only mode first, then `OTP_DEBUG_MCP_CONFIRM=changes` when tracing is needed, the audit log on, and `remote_eval` off.
4. Any MCP client works: Cursor, Copilot, Claude Desktop (docs/clients.md). Without an agent, `scripts/mcp_call.py` calls the tools directly from a script, and docs/walkthroughs.md shows what each one returns. The checks themselves are recon's and *Erlang in Anger*'s ideas, written down.
5. A demo node with the bug, a check that measures it, a conclusion that says what it means, and a blind case that proves an agent finds it from the symptom alone.

## Level

Intermediate: you know what a process, a mailbox and a supervisor are.
You don't need any AI background.

## Short bio

444 characters, within 200–1000.

I have been a Staff Engineer at Samsung Ads since 2022. Before that, I was a Principal Software Engineer at nextVortex (2014–2022) and a Senior Program Developer at SWIFT, the global financial messaging network (2002–2014). I studied at Moscow School No. 2 and hold a PhD in Physics and Mathematics from Moscow State University. I am the author of otp_debug_mcp, an open source MCP server that lets AI agents debug live Erlang and Elixir nodes.

## Notes for the reviewers

If the form has a notes field, use this:

- **The project.** https://github.com/ayarodionov/otp_debug_mcp (MIT
  licensed). Recorded sessions are in docs/walkthroughs.md and the demo
  nodes in examples/.
- **Live demo with a fallback.** The live session needs the model's API.
  A recording of the same session is ready in case the network doesn't
  cooperate: docs/demo/shop.gif, 28 seconds from symptom to cause.
- **It works without an agent too.** The tools are a reading of recon
  and *Erlang in Anger*. Half of the talk is about what the runtime does,
  which a human debugging the node needs to know just as much.

## Outline (20 minutes)

1. **The problem** (2 min). "shop_ex is slow and growing; find out why."
   A shell lets an agent guess; a remote console lets it break things.
2. **The design** (3 min). A hidden node over distribution; nothing
   loaded but recon; procedures that conclude, not a console. Claude Code
   → MCP → otp_debug_mcp → the node.
3. **Live session** (5 min). `examples/elixir/run.sh shop`, then "shop_ex
   keeps getting slower and using more memory. Find out why." The tool
   calls, the conclusion from `diagnose`, the code via `module_code`, the
   fix.
4. **What the runtime hides** (4 min). Two lessons that each became a
   check:
   - a LiveView whose memory looks flat while its assigns keep every
     order, because heaps grow in steps;
   - eight schedulers under a one-CPU container quota: the kernel stops
     the whole VM for most of each period.
5. **When it's over before you look** (2 min). The flight recorder:
   `history` says what rose, from when to when, and which process held
   it.
6. **Safe near production, and tested** (2 min). Read-only mode,
   approvals, the audit log. Blind sessions as a regression suite: 36
   cases, and what they caught that unit tests didn't.
7. **Questions** (2 min).

## Before submitting

- Check the numbers against the repository on the day: 36 blind cases,
  28 s for the shop session.
- If Sessionize asks for a session format or track, choose the
  20-minute talk.
