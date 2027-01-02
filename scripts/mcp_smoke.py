"""Drive the otp_debug_mcp release over stdio JSON-RPC and check the protocol.

Usage: mcp_smoke.py BINARY NODE [TRACE_MODULE]

An empty NODE connects to the server's default, OTP_DEBUG_MCP_NODE.

Exits non-zero on any non-JSON line on stdout, a tool error, a trace that
returns no events, a profile in which no function was called, or a server
that doesn't exit with status 0 when stdin closes.
"""
import json
import os
import signal
import subprocess
import sys
import time

signal.signal(signal.SIGALRM, lambda *_: sys.exit("WATCHDOG: no progress in 90s"))
signal.alarm(90)
binary, target = sys.argv[1], sys.argv[2]
failures = []
proc = subprocess.Popen([binary, "start"], stdin=subprocess.PIPE,
                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def send(msg):
    proc.stdin.write(json.dumps(msg) + "\n")
    proc.stdin.flush()


def recv(expect_id):
    while True:
        line = proc.stdout.readline()
        if not line:
            sys.exit(f"stdout closed early; stderr:\n{proc.stderr.read()}")
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            sys.exit(f"NON-JSON ON STDOUT (protocol corruption): {line!r}")
        if msg.get("id") == expect_id:
            return msg


send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
    "protocolVersion": "2025-06-18", "capabilities": {},
    "clientInfo": {"name": "smoke", "version": "0"}}})
init = recv(1)
print("initialize ->", init["result"]["serverInfo"])
send({"jsonrpc": "2.0", "method": "notifications/initialized"})

send({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
tools = [t["name"] for t in recv(2)["result"]["tools"]]
print("tools ->", tools)


def call(i, name, args):
    send({"jsonrpc": "2.0", "id": i, "method": "tools/call",
          "params": {"name": name, "arguments": args}})
    r = recv(i)["result"]
    err, text = r.get("isError", False), r["content"][0]["text"]
    if err:
        failures.append(f"{name}: {text[:300]}")
    return err, text


err, text = call(3, "connect", {"node": target} if target else {})
print("connect ->", "ERROR" if err else "ok", text[:200])

# This client can't ask the user to approve anything, so no loading.
send({"jsonrpc": "2.0", "id": 8, "method": "tools/call",
      "params": {"name": "load_module", "arguments": {"revert": "erlang"}}})
r = recv(8)["result"]
print("load_module ->", r["content"][0]["text"][:120])
if not r.get("isError") or "Nothing was loaded" not in r["content"][0]["text"]:
    failures.append("load_module: didn't refuse a client that can't ask the user")

# Every node has lists on its code path, unlike the demos compiled in memory.
err, text = call(10, "module_code", {"module": "lists"})
funs = [] if err else json.loads(text)["functions"]
print("module_code ->", "ERROR " + text[:300] if err else f"{len(funs)} functions of lists")
if not err and not funs:
    failures.append("module_code: no functions")

err, text = call(4, "diagnose", {})
if err:
    print("diagnose -> ERROR", text[:500])
else:
    report = json.loads(text)
    for c in report["conclusions"]:
        print(f"  {c['severity']}: {c['conclusion']}")
    # The checks that aren't ok come in full; the rest by name.
    results = report["findings"] + [{"check": c, "status": "ok", "findings": []} for c in report["ok"]]
    for r in results:
        print(f"  {r['check']}: {r['status']}")
    # A demo with a known problem: SMOKE_EXPECT_CRITICAL names the check.
    critical = os.environ.get("SMOKE_EXPECT_CRITICAL")
    if critical and not any(r["check"] == critical and r["status"] == "critical" for r in results):
        failures.append(f"diagnose: {critical} isn't critical")
    # SMOKE_EXPECT_WARNING names checks that must be a warning or worse.
    for check in filter(None, os.environ.get("SMOKE_EXPECT_WARNING", "").split(",")):
        if not any(r["check"] == check and r["status"] in ("warning", "critical") for r in results):
            failures.append(f"diagnose: {check} isn't a warning")
    # A check that fails is a bug in it.
    for r in results:
        if r["status"] == "error":
            failures.append(f"diagnose: {r['check']} failed: {json.dumps(r.get('findings'))[:200]}")
    mq = next(r for r in results if r["check"] == "message_queues")
    if mq["findings"]:
        printed_pid = mq["findings"][0]["pid"]
        err, text = call(40, "process_info", {"pid": printed_pid, "include_state": True})
        state = "" if err else json.loads(text)["state"]
        print(f"process_info({printed_pid}) ->", "ERROR " + text if err else "ok; state: " + state[:90])

err, text = call(11, "recent_errors", {"duration_ms": 2500})
groups = [] if err else json.loads(text)["groups"]
print("recent_errors ->", "ERROR " + text[:300] if err else f"{len(groups)} groups")
for g in groups[:3]:
    print(f"    {g['level']} {g['kind']}: {g.get('reason') or g.get('message')} x{g['events']}")
# A demo that's known to crash: SMOKE_EXPECT_CRASH names who.
expected = os.environ.get("SMOKE_EXPECT_CRASH")
if expected and not any(g["kind"] == "crash" and g.get("who") == expected for g in groups):
    failures.append(f"recent_errors: no crash of {expected}")

# A dump to read: SMOKE_CRASH_DUMP is its path, and SMOKE_CRASH_CAUSE the
# cause expected.
dump = os.environ.get("SMOKE_CRASH_DUMP")
if dump:
    err, text = call(12, "crash_dump", {"path": dump})
    report = {} if err else json.loads(text)
    cause = report.get("cause", {}).get("kind")
    print("crash_dump ->", "ERROR " + text[:300] if err else f"{cause}; {report['findings'][:2]}")
    if not err and cause != os.environ.get("SMOKE_CRASH_CAUSE", cause):
        failures.append(f"crash_dump: cause {cause}")

if len(sys.argv) > 3:
    err, text = call(5, "trace_calls", {"module": sys.argv[3], "max_events": 3})
    events = [] if err else json.loads(text)["events"]
    print("trace_calls ->", "ERROR " + text if err else f"{len(events)} events")
    if not err and not events:
        failures.append("trace_calls: no events")
    for e in events:
        print("   ", e.strip()[:110])
    err, text = call(9, "profile", {"module": sys.argv[3], "duration_ms": 1000})
    rows = [] if err else json.loads(text)["by_time"]
    print("profile ->", "ERROR " + text[:300] if err else f"{len(rows)} functions called")
    if not err and not rows:
        failures.append("profile: no function was called")
    for r in rows[:3]:
        print(f"    {r['function']}: {r['calls']} calls, {r['time_us']} us")
    call(6, "snapshot", {"action": "take"})
    time.sleep(2)
    err, text = call(7, "snapshot", {"action": "diff"})
    print("snapshot diff -> total_message_queue_delta =",
          json.loads(text)["total_message_queue_delta"])

proc.stdin.close()
t0 = time.time()
try:
    proc.wait(timeout=15)
    print(f"exit after stdin close -> code {proc.returncode} in {time.time() - t0:.1f}s")
    if proc.returncode != 0:
        failures.append(f"server exited with status {proc.returncode} when stdin closed")
except subprocess.TimeoutExpired:
    proc.kill()
    print("exit after stdin close -> HUNG, killed")
    failures.append("server did not exit when stdin closed")

if failures:
    sys.exit("FAILED:\n  " + "\n  ".join(failures))
print("OK")
