#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["websockets>=13,<17"]
# ///
"""The WebSocket half of scripts/test-factory-dashboard.sh. Talks to a dashboard the shell test started:

    ws-test.py PORT SERVER_PID STATE_DIR LOG_DIR

It changes files in those two throwaway directories and checks what the server pushes. Prints `FAIL: ...` for each
failed check and `ws-test: N passed, M failed`; exits 1 on a failure."""
import json
import os
import socket
import subprocess
import sys
import time

from websockets.exceptions import InvalidStatus
from websockets.sync.client import connect

PORT, PID, STATE, LOGS = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
URL = "ws://127.0.0.1:%d/ws" % PORT
OWN = "http://127.0.0.1:%d" % PORT
passed = failed = 0


def check(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
    else:
        failed += 1
        print("FAIL: %s: want %r, got %r" % (name, want, got))


def open_ws(query="", **kw):
    kw.setdefault("origin", OWN)
    return connect(URL + query, open_timeout=5, **kw)


def refused(**kw):
    """The HTTP status of a refused upgrade, or 'accepted'."""
    try:
        with open_ws(**kw):
            return "accepted"
    except InvalidStatus as e:
        return e.response.status_code


def raw_upgrade(host, origin="__own__", target="/ws"):
    """The status of a hand-written upgrade request (the client library sets Host itself): 101 when accepted."""
    lines = ["GET %s HTTP/1.1" % target, "Host: %s" % host, "Upgrade: websocket", "Connection: Upgrade",
             "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Version: 13"]
    if origin == "__own__":
        origin = OWN
    if origin:
        lines.append("Origin: %s" % origin)
    with socket.create_connection(("127.0.0.1", PORT), timeout=5) as s:
        s.sendall(("\r\n".join(lines) + "\r\n\r\n").encode())
        return int(s.recv(200).split(b" ", 2)[1])


def recv(ws, timeout=2.0):
    """The next message as a dict, or None when none arrives in time."""
    try:
        return json.loads(ws.recv(timeout=timeout))
    except TimeoutError:
        return None


def recv_type(ws, kind, timeout=2.0):
    end = time.time() + timeout
    while time.time() < end:
        m = recv(ws, max(0.05, end - time.time()))
        if m and m.get("type") == kind:
            return m
    return None


def threads():
    out = subprocess.run(["ps", "-M", "-p", PID], capture_output=True, text=True).stdout.strip().splitlines()
    return max(0, len(out) - 1)


def path(*p):
    return os.path.join(*p)


# ---- the safety rules: Host and Origin on an upgrade
check("loopback host and own origin are accepted", refused(), "accepted")
own = "127.0.0.1:%d" % PORT
check("localhost Host and Origin are accepted", raw_upgrade("localhost:%d" % PORT, "http://localhost:%d" % PORT), 101)
check("foreign Origin refused", raw_upgrade(own, "http://evil.example"), 403)
check("loopback Origin on another port refused", raw_upgrade(own, "http://127.0.0.1:%d" % (PORT + 1)), 403)
check("foreign scheme in Origin refused", raw_upgrade(own, "https://127.0.0.1:%d" % PORT), 403)
check("missing Origin refused", raw_upgrade(own, None), 403)
check("null Origin refused", raw_upgrade(own, "null"), 403)
check("foreign Host refused", raw_upgrade("evil.example:%d" % PORT), 403)
check("foreign Host refused even with a loopback Origin", raw_upgrade("evil.example"), 403)
check("loopback Host on another port refused", raw_upgrade("127.0.0.1:%d" % (PORT + 1)), 403)
check("Host without a port refused", raw_upgrade("127.0.0.1"), 403)
check("the library refuses a foreign Origin too", refused(origin="http://evil.example"), 403)
check("and a missing one", refused(origin=None), 403)

check("bulletfarm.localhost Host and Origin are accepted",
      raw_upgrade("bulletfarm.localhost:%d" % PORT, "http://bulletfarm.localhost:%d" % PORT), 101)
check("a page on the IPv6 address is accepted", raw_upgrade("[::1]:%d" % PORT, "http://[::1]:%d" % PORT), 101)
check("a path other than /ws is not upgraded", raw_upgrade(own, OWN, "/other"), 404)

# ---- a page looks at one project: the project in the address, or a select message
os.utime(path(STATE, "board-all.json"))
one = open_ws("?project=nope")
m = recv_type(one, "reload", 2.5)
check("a project that is not there is answered with reload", bool(m), True)
one.send(json.dumps({"type": "select", "project": "factory"}))
time.sleep(0.2)
os.utime(path(STATE, "board-all.json"))
m = recv_type(one, "status", 2.5)
check("after select the status is for that project", m and (m["project"], m["data"]["selected"]), ("factory", "factory"))
one.close()
time.sleep(1.5)

# ---- nothing changes: nothing is sent
base = threads()
a, b, c = open_ws(), open_ws(), open_ws()
for w in (a, b, c):
    check("a new tab is sent the doctor state first", (recv(w, 2.0) or {}).get("type"), "doctor")
check("quiet: no message while nothing changes", [recv(w, 2.6) for w in (a, b, c)], [None, None, None])

# ---- a change to a watched file reaches every tab within 2 seconds
with open(path(STATE, "runs.jsonl"), "a") as f:
    f.write(json.dumps({"run_id": "r9", "kind": "sweep", "issues": ["ACM-9"], "started_at": "2026-01-04T10:00:00Z",
                        "wall_seconds": 60, "cost_usd": 0.25, "exit": 0}) + "\n")
t0 = time.time()
msgs = [recv_type(w, "status", 2.0) for w in (a, b, c)]
check("runs.jsonl change is pushed to every tab", [bool(m) for m in msgs], [True, True, True])
check("the pushed status has the new run", msgs[0] and msgs[0]["data"]["runs"][-1]["run_id"], "r9")
check("within 2 seconds", time.time() - t0 < 2.0, True)
check("quiet again after a push", recv(a, 1.5), None)

# ---- a live run: the lock appears, then its log grows
run_log = path(LOGS, "run-live.log")
with open(run_log, "w") as f:
    f.write("exit 0\n")
recv_type(a, "status", 2.0)  # a new log file changes the list of logs
os.mkdir(path(STATE, "watcher.lock"))
with open(path(STATE, "watcher.lock", "info"), "w") as f:
    f.write("%s\t%d\tx\n" % (PID, int(time.time()) - 5))
with open(path(STATE, "watcher.lock", "meta"), "w") as f:
    f.write('{"id":"live1","kind":"sweep","issues":["ACM-7"]}')
with open(path(STATE, "watcher.lock", "log"), "w") as f:
    f.write(run_log)
m = None
for _ in range(4):  # the lock is written in pieces, so a push may show only some of them
    m = recv_type(a, "live", 2.0)
    if m and m["live"]["runs"] and m["live"]["runs"][0]["issues"] == ["ACM-7"]:
        break
check("a live run is pushed", m and m["live"]["runs"][0]["issues"], ["ACM-7"])
check("a live push carries the rate limit field", m and "rate_limit" in m, True)
recv_type(a, "live", 1.0)
while recv(a, 0.7):
    pass
with open(run_log, "a") as f:
    f.write(json.dumps({"type": "rate_limit_event", "rate_limit_info": {"unifiedWindows": {}}}) + "\n")
m = recv_type(a, "live", 2.0)
check("a live run log change is pushed as live state, not a full status", bool(m), True)
check("with the run progress", m and m["live"]["runs"][0]["progress"]["events"], 1)

# ---- a followed log gets appended lines only
log = path(LOGS, "gate.log")
with open(log, "w") as f:
    f.write("2026-01-05 10:00:00 one\n2026-01-05 10:00:01 two\n")
w = open_ws()
w.send(json.dumps({"type": "follow", "name": "gate.log", "tail": 500}))
m = recv_type(w, "log", 2.0)
check("follow starts with the tail", m and (m["reset"], m["text"]), (True, "2026-01-05 10:00:00 one\n2026-01-05 10:00:01 two"))
with open(log, "a") as f:
    f.write("2026-01-05 10:00:02 three\n")
m = recv_type(w, "log", 2.0)
check("an appended line arrives alone", m and (m["reset"], m["text"]), (False, "2026-01-05 10:00:02 three"))
with open(log, "a") as f:
    f.write("2026-01-05 10:00:03 par")
check("a half-written line waits", recv_type(w, "log", 1.2), None)
with open(log, "a") as f:
    f.write("tial\n2026-01-05 10:00:04 five\n")
m = recv_type(w, "log", 2.0)
check("and arrives whole with the next line", m and m["text"], "2026-01-05 10:00:03 partial\n2026-01-05 10:00:04 five")
os.rename(log, log + ".1")
with open(log, "w") as f:
    f.write("2026-01-06 09:00:00 fresh\n")
m = recv_type(w, "log", 2.0)
check("a rotated log starts over", m and (m["reset"], m["text"]), (True, "2026-01-06 09:00:00 fresh"))
with open(log, "w") as f:
    f.write("x\n")
m = recv_type(w, "log", 2.0)
check("a truncated log starts over", m and (m["reset"], m["text"]), (True, "x"))
with open(log, "a") as f:
    f.write("y\n")
m = recv_type(w, "log", 2.0)
check("and goes on appending after that", m and (m["reset"], m["text"]), (False, "y"))
w.send(json.dumps({"type": "follow", "name": "gate.log", "tail": 500, "grep": "keep"}))
recv_type(w, "log", 2.0)
with open(log, "a") as f:
    f.write("drop this\nkeep this\n")
m = recv_type(w, "log", 2.0)
check("the filter applies to appended lines", m and m["text"], "keep this")
w.send(json.dumps({"type": "follow", "name": "../state/runs.jsonl"}))
m = recv_type(w, "log", 2.0)
check("a path outside the logs is not followed", m and m.get("error"), "no such log")
w.send(json.dumps({"type": "unfollow"}))
time.sleep(0.3)
with open(log, "a") as f:
    f.write("after unfollow\n")
check("nothing after unfollow", recv_type(w, "log", 1.2), None)
w.close()

# ---- a tab that stops reading must not hold up the others, and is dropped
big = path(LOGS, "big.log")
with open(big, "w") as f:
    f.write("start\n")
stall = socket.socket()
stall.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
stall.connect(("127.0.0.1", PORT))
stall.sendall(("GET /ws HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nOrigin: %s\r\n\r\n"
               % (PORT, OWN)).encode())
stall.recv(4096)
body = json.dumps({"type": "follow", "name": "big.log", "tail": 20000}).encode()
stall.sendall(bytes([0x81, 0x80 | len(body)]) + b"\0\0\0\0" + body)  # a masked text frame (mask of zeros)
time.sleep(0.5)
line = ("x" * 1000 + "\n") * 1000
for _ in range(12):  # about 12 MB, far more than the socket buffers hold
    with open(big, "a") as f:
        f.write(line)
    time.sleep(0.6)
t0 = time.time()
os.utime(path(STATE, "board-all.json"))
m = recv_type(b, "status", 3.0)
check("a stalled tab does not delay the others", bool(m) and time.time() - t0 < 3.0, True)
stall.settimeout(1)
end, closed = time.time() + 20, False
while time.time() < end and not closed:  # drain what is buffered; the server must have closed the connection
    try:
        if not stall.recv(65536):
            closed = True
    except TimeoutError:
        pass
    except OSError:
        closed = True
check("the stalled tab is dropped", closed, True)
stall.close()
os.utime(path(STATE, "board-all.json"))
check("and the others still get pushes", bool(recv_type(b, "status", 2.0)), True)

# ---- tabs come and go: closing one leaves the others working and leaks no thread
more = [open_ws() for _ in range(10)]
for x in more:
    x.send(json.dumps({"type": "follow", "name": "gate.log"}))
for x in more:
    x.close()
a.close()
time.sleep(1.5)
os.utime(path(STATE, "board-all.json"))
m = recv_type(b, "status", 2.0)
check("the other tabs still get pushes", bool(m), True)
b.close()
c.close()
time.sleep(2.0)
check("no thread is left behind by closed tabs", threads() <= base + 1, True)

print("ws-test: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
