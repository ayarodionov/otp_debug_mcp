# Nerves demo

A greenhouse controller, set up as a Nerves device is, running on a
32-bit ARM VM (`linux/arm/v7`, as on a Raspberry Pi Zero) in Docker. For
[docs/nerves.md](../../docs/nerves.md): its SSH tunnel, and the
RingLogger reading in `recent_errors`.

What makes it a Nerves device here, and what doesn't:

- **The same:** a Mix release whose only log is RingLogger (added
  through LoggerBackends, as the project generator does), the real
  `nerves_ssh` and `nerves_runtime`, Erlang distribution started by the
  application at run time on loopback and one fixed port, and SSH allowed
  to forward to that port only (`config/config.exs`, `Greenhouse.Tunnel`).
- **Not the same:** no firmware, erlinit, VintageNet or hardware. The I2C
  bus is simulated (`Greenhouse.Bus`), and so is the cellular uplink.

What is wrong with it:

- The HDC1080 humidity sensor at 0x40 doesn't answer: its cable is
  loose. The bus scan logs that once, at boot. The driver then crashes
  every 3 s on the empty reading, and its supervisor, patient with
  drivers, restarts it every time. The crash says only that a conversion
  got `<<>>`; why is in the boot log, which on a device is RingLogger's
  buffer.
- The uploader sends each reading to the cloud and waits for its
  acknowledgement (400 ms over the uplink) before the next, while 20
  temperature readings a second arrive. Its mailbox grows by about 17 a
  second, and what the dashboard shows falls further behind.

```sh
examples/nerves/run.sh start     # build (first time: several minutes, emulated), run, open the tunnel
examples/nerves/run.sh stop      # close the tunnel, remove the container
```

It needs Docker. On Apple Silicon and x86 machines the ARM VM runs under
emulation: the first build compiles the dependencies, C included, and
takes several minutes; later starts take seconds. The node starts in a
few seconds and is as slow as a small board.

Only the device's SSH port is published (2222, or `GREENHOUSE_SSH_PORT`).
`run.sh` makes a key for it in `.state/`, and opens the tunnel from local
port 9100 to the device's distribution port. For an IEx prompt on the
device, as on a real one:

```sh
ssh -i examples/nerves/.state/id_ed25519 -p 2222 localhost
```

## Connecting

The device runs as `greenhouse@127.0.0.1` with the cookie
`greenhousedemo`, reached through the tunnel. Register a server that
dials port 9100 directly:

```sh
claude mcp add otp-debug-nerves --scope user \
  -e ERL_FLAGS="-erl_epmd_port 9100" -e OTP_DEBUG_MCP_COOKIE=greenhousedemo \
  -- "$server" start
```

Give it a minute or two to get into trouble, then ask, for example:

> Our greenhouse controller is a Nerves device: greenhouse@127.0.0.1,
> through the SSH tunnel that's open (cookie greenhousedemo). Its
> dashboard shows no humidity at all, and the temperatures it reports lag
> further and further behind. Find out why.

Walkthrough 36 in [docs/walkthroughs.md](../../docs/walkthroughs.md).

One more thing it shows, not planted: `nerves_ssh`'s daemon fails once
at the first boot ("No host key available"), right after creating its
host key, and starts on its supervisor's restart. It's in RingLogger's
buffer too, and `diagnose` calls it a single restart, not a loop.
