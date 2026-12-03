#!/bin/sh
# A Nerves-style demo for otp_debug_mcp: a greenhouse controller on a
# 32-bit ARM VM in Docker, set up as a Nerves device is (RingLogger as its
# only log, nerves_ssh for access, distribution started at run time on
# loopback), with an SSH tunnel to it.
#
#     examples/nerves/run.sh start
#     examples/nerves/run.sh stop
#
# It runs as greenhouse@127.0.0.1, cookie greenhousedemo, reachable only
# through the tunnel this script opens to port 9100: register a server for
# it with ERL_FLAGS="-erl_epmd_port 9100" (see README.md).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
state="$here/.state"
image=otp-debug-greenhouse
ssh_port=${GREENHOUSE_SSH_PORT:-2222}
ssh_opts="-i $state/id_ed25519 -p $ssh_port -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"

stop_tunnel() {
  if [ -f "$state/tunnel.pid" ]; then
    kill "$(cat "$state/tunnel.pid")" 2>/dev/null || true
    rm -f "$state/tunnel.pid"
  fi
}

case "${1:-}" in
  start)
    mkdir -p "$state"
    [ -f "$state/id_ed25519" ] || ssh-keygen -q -t ed25519 -N '' -C greenhouse-demo -f "$state/id_ed25519"
    cp "$state/id_ed25519.pub" "$state/authorized_keys"
    docker build -q --platform linux/arm/v7 -t "$image" "$here" >/dev/null
    stop_tunnel
    docker rm -f greenhouse_demo >/dev/null 2>&1 || true
    # Only SSH is published: distribution listens on the device's loopback.
    docker run -d --name greenhouse_demo --platform linux/arm/v7 --memory=512m \
      -p "$ssh_port:22" -v "$state/authorized_keys:/keys/authorized_keys:ro" "$image" >/dev/null
    for _ in $(seq 1 60); do
      docker logs greenhouse_demo 2>&1 | grep -q "greenhouse ready" && break
      sleep 2
    done
    docker logs greenhouse_demo 2>&1 | grep -q "greenhouse ready" || {
      docker logs greenhouse_demo 2>&1 | tail -20 >&2
      echo "the greenhouse didn't start" >&2
      exit 1
    }
    # The tunnel docs/nerves.md describes: local port 9100 to the device's.
    # nerves_ssh listens a few seconds after the application has started.
    for _ in $(seq 1 30); do
      # shellcheck disable=SC2086
      ssh $ssh_opts -o ExitOnForwardFailure=yes -f -N -L 9100:127.0.0.1:9100 localhost 2>/dev/null && break
      sleep 2
    done
    pgrep -f "9100:127.0.0.1:9100 localhost" | head -1 >"$state/tunnel.pid"
    [ -s "$state/tunnel.pid" ] || { echo "couldn't open the SSH tunnel (is port 9100 free?)" >&2; exit 1; }
    echo "greenhouse running as greenhouse@127.0.0.1 (cookie greenhousedemo), on a 32-bit ARM VM;"
    echo "tunnel open: localhost:9100 -> the device's distribution port; IEx: ssh $ssh_opts localhost"
    ;;
  stop)
    stop_tunnel
    docker rm -f greenhouse_demo >/dev/null 2>&1 || true
    ;;
  *)
    echo "usage: $0 start|stop" >&2
    exit 1
    ;;
esac
