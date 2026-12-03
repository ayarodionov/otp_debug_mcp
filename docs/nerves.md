# Nerves devices

A [Nerves](https://nerves-project.org) device is a BEAM node like any
other, so every tool works on it. It runs for months on little memory,
often where nobody can attach a shell, and that is what otp-debug is good
at: memory that grows slowly (`diagnose`, `snapshot`), a driver or a
network interface that keeps restarting (`supervisor_restarts`,
`recent_errors`), ports and NIFs (MuonTrap daemons, VintageNet's helper
programs, `circuits_*`), mailboxes that back up with sensor events.

The server runs on your computer, not on the device, and attaches to it
over Erlang distribution. Nerves doesn't start distribution, so the device
needs a few lines for that. This page has two ways to do it, and what is
different about a device once you're connected.

[examples/nerves](../examples/nerves) is a device to try it on: a
greenhouse controller set up this way, on a 32-bit ARM VM in Docker.

- [On the same network](#on-the-same-network)
- [Through SSH](#through-ssh)
- [What is different on a device](#what-is-different-on-a-device)
- [What was tested](#what-was-tested)

Read [Before pointing it at production](scenarios.md#before-pointing-it-at-production)
first: the cookie gives full control of the device, and tool output goes
to the AI provider.

## On the same network

This is the recipe from
[nerves_pack](https://hexdocs.pm/nerves_pack/readme.html#erlang-distribution).
In an IEx session on the device (`ssh nerves.local`):

```elixir
iex> System.cmd("epmd", ["-daemon"])
iex> Node.start(:"nerves@nerves.local")
iex> Node.set_cookie(:my_secret_cookie)
```

The host part of the name must be one your computer can resolve: the
project generator has `mdns_lite` advertise `nerves.local` and
`nerves-1234.local` (from the serial number). With more than one device on
the network, use the second.

Then `connect` to `nerves@nerves.local`. Give the server the cookie in its
MCP configuration (`OTP_DEBUG_MCP_COOKIE`, see
[Keeping the cookie out of the conversation](production.md#keeping-the-cookie-out-of-the-conversation))
rather than in the conversation.

This opens the device's distribution port, and epmd's, to the whole
network: anyone there with the cookie controls the device. Fine on a bench;
for anything else, use SSH.

## Through SSH

Devices made with the project generator already run `nerves_ssh`, with
your public keys. The node can then listen on loopback only, on one fixed
port, and only the SSH tunnel reaches it.

**1. Let SSH forward to that one port.** `nerves_ssh` is Erlang's own SSH
daemon, which refuses `ssh -L` unless `tcpip_tunnel_in` is set. Allow only
the distribution port, in `config/target.exs`:

```elixir
config :nerves_ssh,
  authorized_keys: Enum.map(keys, &File.read!/1),
  # ssh -L to the Erlang distribution port, and nothing else.
  daemon_option_overrides: [tcpip_tunnel_in: {MyApp.Tunnel, :allow?, 2}]
```

```elixir
defmodule MyApp.Tunnel do
  @doc "Called by the SSH daemon for each ssh -L channel."
  def allow?(host, port), do: {host, port} == {~c"127.0.0.1", 9100}
end
```

Config can't hold a function, so `nerves_ssh` takes `{module, function,
arity}` here and turns it into one (on OTP 28 and later, by its README).
`tcpip_tunnel_in: true` works too, but lets anyone with a key reach any
port on the device and its network. (`tcpip_tunnel_out` is the other
direction, `ssh -R`, and doesn't help here.)

**2. Start distribution on loopback, on that port.** At run time, as in
nerves_pack's recipe, but with the port fixed first, for example in your
application's `start/2`:

```elixir
{_, 0} = System.cmd("epmd", ["-daemon"])
Application.put_env(:kernel, :inet_dist_listen_min, 9100)
Application.put_env(:kernel, :inet_dist_listen_max, 9100)
Application.put_env(:kernel, :inet_dist_use_interface, {127, 0, 0, 1})
{:ok, _} = Node.start(:"nerves@127.0.0.1")
Node.set_cookie(:my_secret_cookie)
```

**3. On your computer**, open the tunnel and run the server with
`-erl_epmd_port 9100`, so it dials that port instead of asking epmd:

```sh
ssh -N -L 9100:127.0.0.1:9100 nerves-1234.local
```

```sh
claude mcp add -e ERL_FLAGS="-erl_epmd_port 9100" -e OTP_DEBUG_MCP_COOKIE=my_secret_cookie \
  otp-debug -- /path/to/bin/otp_debug_mcp start
```

and `connect` to `nerves@127.0.0.1`. Every device is then
`nerves@127.0.0.1`, so the server talks to one device at a time: close the
tunnel and open one to the next.

A device in the field, behind NAT, is reachable this way only if you can
SSH to it. NervesHub's remote console is a web IEx session, not
distribution: otp-debug can't use it.

## What is different on a device

- **Logs are in memory.** The project generator logs to RingLogger, not to
  a file or the console. `recent_errors` reads RingLogger's buffer, so
  errors from before you connected are there, under `ring_logger`, grouped,
  with when the first and the latest were logged (the device's clock, as
  Logger stamped them). `diagnose`'s `logs` check says how full the buffer
  is. A reboot empties it unless RingLogger has a `persist_path`. Only the
  newest 300 matching entries are sent, each cut at 1,500 bytes, so a slow
  link isn't flooded.
- **Crash dumps survive the reboot.** Nerves systems write them to
  `/root/erl_crash.dump`, on the application partition (set in the
  system's `/etc/erlinit.config`; `nerves_system_rpi0` does). Copy it
  off with `sftp nerves-1234.local:/root/erl_crash.dump .` and read it with
  `crash_dump`. They allow 5 seconds for writing one
  (`ERL_CRASH_DUMP_SECONDS=5`), so a big node's dump may be cut short.
- **32-bit boards.** The Pi Zero, the BeagleBone and several Raspberry Pi
  systems run a 32-bit VM, whose word is 4 bytes. Sizes counted in words
  (ETS tables, heaps) are converted with the device's word size.
- **No container.** `vm_config` compares the VM with a container's CPU
  quota and memory limit. A device has neither, so it leaves them out, and
  it doesn't compare memory with the board's RAM: read that in IEx on the
  device, `File.read!("/proc/meminfo")`.
- **Small CPUs.** A Pi Zero has one slow core, so tracing and profiling
  take their time from everything else the device runs. Keep `trace_calls` to one module, 20 events
  and 10 seconds or less, and `profile` to one module for a few seconds;
  `hot_spots` only samples, and costs less.

## What was tested

Without a physical device: a 32-bit ARM VM (`linux/arm/v7`, OTP 28,
Elixir 1.19) in Docker, under emulation. It ran Erlang's SSH daemon, the one
`nerves_ssh` runs, with key login and `tcpip_tunnel_in` given as a function
allowing only port 9100 (directly, not through `nerves_ssh`'s `{module,
function, arity}` conversion), RingLogger 0.11.7 through LoggerBackends as
the project generator configures it, and distribution started as in step 2. Only the
SSH port was published. The node was unreachable without the tunnel;
through it, `connect`, `diagnose` and `recent_errors` worked, `ring_logger`
held the errors logged before connecting, and a tunnel to any other port
was refused. ETS and heap sizes matched the VM's own counts. The test
suite covers the RingLogger reading (`test/otp_debug_mcp/ring_logger_test.exs`).
The mDNS recipe is nerves_pack's own and wasn't repeated here.
