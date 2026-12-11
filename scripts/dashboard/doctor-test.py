#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["websockets>=13,<17"]
# ///
"""The doctor half of scripts/test-factory-dashboard.sh (BUL-20). Talks to a dashboard the shell test started with a stub
doctor script (FACTORY_DASHBOARD_DOCTOR) and a short time limit:

    doctor-test.py PORT MODE_FILE CHILD_PID_FILE

The stub reads its behaviour from MODE_FILE: `slow` (prints a passing check, waits for a GO file next to the mode file,
then prints a failing one and exits 1), `secret` (prints a token), `longfix` (prints a 2000-character fix line), `hang` (starts a child that sleeps, then waits).
Prints `FAIL: ...` per failed check and `ws-test: N passed, M failed`."""
import json
import os
import re
import socket
import sys
import time
import urllib.request

from websockets.exceptions import InvalidStatus
from websockets.sync.client import connect

PORT, MODE, CHILD = int(sys.argv[1]), sys.argv[2], sys.argv[3]
GO = os.path.join(os.path.dirname(MODE), "GO")
OWN = "http://127.0.0.1:%d" % PORT
passed = failed = 0


def check(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
    else:
        failed += 1
        print("FAIL: %s: want %r, got %r" % (name, want, got))


def open_ws(origin=OWN):
    kw = {"origin": origin} if origin else {}
    return connect("ws://127.0.0.1:%d/ws" % PORT, open_timeout=5, **kw)


def recv(ws, timeout=2.0):
    try:
        return json.loads(ws.recv(timeout=timeout))
    except TimeoutError:
        return None


def until(ws, pred, timeout=6.0):
    """The first message that satisfies pred, or None."""
    end = time.time() + timeout
    while time.time() < end:
        m = recv(ws, max(0.05, end - time.time()))
        if m is not None and pred(m):
            return m
    return None


def mode(m):
    with open(MODE, "w") as f:
        f.write(m)


def run(ws, token, project="all"):
    ws.send(json.dumps({"type": "doctor_run", "token": token, "project": project}))


def run_to_end(ws, timeout=6.0):
    """Start a run and wait for it to end (older queued messages are skipped)."""
    while recv(ws, 0.3) is not None:  # what an earlier run left in this tab's queue
        pass
    run(ws, TOKEN)
    until(ws, lambda m: m.get("type") == "doctor" and m["state"]["running"], 3)
    return until(ws, done, timeout)


def kind(k):
    return lambda m: m.get("type") == k


def done(m):
    return m.get("type") == "doctor" and not m["state"]["running"] and m["state"]["result"] is not None


page = urllib.request.urlopen(OWN + "/").read().decode()
tok = re.search(r'name="doctor-token" content="([^"]+)"', page)
TOKEN = tok.group(1) if tok else ""
check("the page carries a token the server made", bool(TOKEN) and TOKEN != "__DOCTOR_TOKEN__", True)

# ---- refusals: nothing starts
mode("slow")
a = open_ws()
until(a, kind("doctor"))
for name, token in (("no token", None), ("wrong token", "x" * len(TOKEN)), ("empty token", "")):
    a.send(json.dumps({"type": "doctor_run", "token": token, "project": "all"}))
    m = until(a, kind("doctor_notice"), 2)
    check("%s is refused" % name, bool(m) and m["text"].startswith("refused"), True)
run(a, TOKEN, "no-such-project")
m = until(a, kind("doctor_notice"), 2)
check("an unknown project is refused", bool(m) and "unknown project" in m["text"], True)
check("nothing ran after the refusals", until(a, kind("doctor_line"), 0.5), None)
for origin, label in ((None, "no Origin"), ("http://evil.example", "a foreign Origin"), ("http://127.0.0.1:1", "another port")):
    try:
        with open_ws(origin):
            got = "accepted"
    except InvalidStatus as e:
        got = e.response.status_code
    check("a socket with %s is refused" % label, got, 403)
s = socket.create_connection(("127.0.0.1", PORT), timeout=5)
s.sendall(("GET /ws HTTP/1.1\r\nHost: evil.example\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
           "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nOrigin: %s\r\n\r\n" % OWN).encode())
check("a foreign Host is refused", int(s.recv(200).split(b" ", 2)[1]) != 101, True)
s.close()

# ---- a run streams: lines arrive while it is still running
if os.path.exists(GO):
    os.remove(GO)
b = open_ws()
until(b, kind("doctor"))
run(a, TOKEN)
first = until(b, kind("doctor_line"), 5)
check("the first line arrives while the script still runs", bool(first) and first["line"]["text"].startswith("ok"), True)
check("a passed check has level ok", first and first["line"]["level"], "ok")
run(b, TOKEN)
m = until(b, kind("doctor_notice"), 3)
check("a second request during a run is told so", bool(m) and "already in progress" in m["text"], True)
c = open_ws()
snap = until(c, kind("doctor"), 3)
check("another tab sees the run in progress", bool(snap) and snap["state"]["running"], True)
check("and the lines so far", bool(snap) and [x["text"][:2] for x in snap["state"]["lines"]], ["ok"])
c.close()
open(GO, "w").close()
end = until(b, done, 6)
check("the run ends with a result", bool(end), True)
r = end["state"]["result"] if end else {}
check("one run happened, not two", [x["text"] for x in end["state"]["lines"]] if end else None,
      ["ok   1 first: fine", "FAIL 2 second: broken"])
check("a failed check has level fail", end and end["state"]["lines"][1]["level"], "fail")
check("the exit status is kept", r.get("exit"), 1)
check("the counts are kept", (r.get("passed"), r.get("failed")), (1, 1))
check("the duration is kept", isinstance(r.get("seconds"), float), True)
check("it was not stopped", r.get("stopped"), None)
d = open_ws()
snap = until(d, kind("doctor"), 3)
check("a tab opened later sees the last result", bool(snap) and snap["state"]["result"]["exit"] == 1, True)
d.close()

# ---- secrets never reach the page
mode("secret")
end = run_to_end(a)
text = json.dumps(end["state"]["lines"]) if end else ""
check("a token in the output is hidden", "lin_api_" in text or "abcdefghijklmnopqrstuvwxyz" in text, False)
check("and the line is still there", "[hidden]" in text, True)
# ---- a long fix line (several commands) is not cut short
mode("longfix")
end = run_to_end(a)
text = json.dumps(end["state"]["lines"]) if end else ""
check("the longest fix line keeps its end", "ENDMARK" in text, True)
# ---- the time limit stops the run and its child processes
mode("hang")
end = run_to_end(a, 10)
check("a run over the time limit is stopped", bool(end) and end["state"]["result"]["stopped"], "time")
pid = int(open(CHILD).read().strip()) if os.path.exists(CHILD) else 0
time.sleep(0.5)
alive = True
try:
    os.kill(pid, 0)
except ProcessLookupError:
    alive = False
check("its child process is gone", alive, False)

# ---- leave a run going: the shell test stops the server and checks the child is gone
mode("hang")
run(a, TOKEN)
until(a, lambda m: m.get("type") == "doctor" and m["state"]["running"], 3)
time.sleep(0.5)
a.close()
b.close()
print("ws-test: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
