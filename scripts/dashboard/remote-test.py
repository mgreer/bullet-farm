#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["websockets>=13,<17"]
# ///
"""The client of scripts/test-dashboard-remote.sh (BUL-61):

    remote-test.py on|off PORT DIR

Sends requests the way `tailscale serve` forwards them (Host of the tailnet name, a Tailscale-User-Login header) to a
dashboard the shell test started on loopback. `on`: the Mac-wide setting is on; `off`: it is not. DIR holds auth.log, which
the stand-in confirmation prompt writes to: a save from the phone must never reach it.
Prints `FAIL: ...` per failed check and `remote-test: N passed, M failed`; exits 1 on a failure."""
import json
import os
import socket
import sys
import time

MODE, PORT, DIR = sys.argv[1], int(sys.argv[2]), sys.argv[3]
HOST = "mac-studio.tail1234.ts.net"
LOGIN = "owner@example.com"
AUTH = os.path.join(DIR, "auth.log")
passed = failed = 0


def check(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
    else:
        failed += 1
        print("FAIL: %s: want %r, got %r" % (name, want, got))


def request(path="/", host=HOST, login=LOGIN, extra=(), upgrade=False, origin=None):
    """(status, headers lowercased, body) of one hand-written request."""
    lines = ["GET %s HTTP/1.1" % path, "Host: %s" % host]
    if login is not None:
        lines.append("Tailscale-User-Login: %s" % login)
    lines += list(extra)
    if upgrade:
        lines += ["Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Version: 13"]
        if origin:
            lines.append("Origin: %s" % origin)
    with socket.create_connection(("127.0.0.1", PORT), timeout=5) as s:
        s.sendall(("\r\n".join(lines) + "\r\nConnection: close\r\n\r\n").encode() if not upgrade else ("\r\n".join(lines) + "\r\n\r\n").encode())
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = s.recv(65536)
            if not chunk:
                break
            data += chunk
        head, _, body = data.partition(b"\r\n\r\n")
        hl = head.decode("latin-1").split("\r\n")
        headers = {l.split(":", 1)[0].lower(): l.split(":", 1)[1].strip() for l in hl[1:] if ":" in l}
        if not upgrade:
            want = int(headers.get("content-length", "0"))
            while len(body) < want:
                chunk = s.recv(65536)
                if not chunk:
                    break
                body += chunk
        return int(hl[0].split(" ")[1]), headers, body


def status(*a, **kw):
    return request(*a, **kw)[0]


if MODE == "off":
    check("off: the tailnet name is refused like any foreign Host", status("/api/status"), 403)
    check("off: even with the login header", status("/"), 403)
    check("off: loopback still works", status("/api/status", host="127.0.0.1:%d" % PORT, login=None), 200)
    check("off: loopback with the proxy header is as before", status("/api/status", host="127.0.0.1:%d" % PORT), 200)
    check("off: a WebSocket on the tailnet name is refused", status("/ws", upgrade=True, origin="https://" + HOST), 403)
    print("remote-test: %d passed, %d failed" % (passed, failed))
    sys.exit(1 if failed else 0)

from websockets.sync.client import connect  # noqa: E402

# ---- pages and API calls
for path in ("/", "/api/status", "/api/config", "/api/live", "/api/logs", "/assets/app.js"):
    check("the allowed login gets %s" % path, status(path), 200)
check("Host with :443 is accepted", status("/api/status", host=HOST + ":443"), 200)
check("Host in other case is accepted", status("/api/status", host=HOST.upper()), 200)
check("login in other case is accepted", status("/api/status", login=LOGIN.upper()), 200)
check("no login is refused", status("/api/status", login=None), 403)
check("a different login is refused", status("/api/status", login="someone@example.com"), 403)
check("an empty login is refused", status("/api/status", login=""), 403)
check("a login that only starts like it is refused", status("/api/status", login=LOGIN + ".evil"), 403)
check("page refused without a login", status("/", login=None), 403)
check("/api/config refused with a different login", status("/api/config", login="someone@example.com"), 403)
check("the host with another port is refused", status("/api/status", host=HOST + ":8080"), 403)
check("a host that only ends like it is refused", status("/api/status", host="evil." + HOST), 403)
check("a host that only starts like it is refused", status("/api/status", host=HOST + ".evil.example"), 403)
check("a foreign Host is refused", status("/api/status", host="evil.example"), 403)
check("a foreign Host with the allowed login is refused", status("/api/status", host="evil.example", login=LOGIN), 403)
# a tailnet peer can send any Host through serve: loopback names through the proxy are not local requests
check("Host: localhost through the proxy with a different login is refused", status("/api/status", host="localhost:%d" % PORT, login="someone@example.com"), 403)
check("Host: localhost through the proxy with no login is refused", status("/api/status", host="127.0.0.1:%d" % PORT, login=None, extra=["X-Forwarded-For: 100.64.0.9"]), 403)
check("Host: localhost through the proxy with the right login is refused (not the tailnet name)", status("/api/status", host="localhost:%d" % PORT, login=LOGIN), 403)
check("a tagged device (no login, forwarded) is refused", status("/", host=HOST, login=None, extra=["X-Forwarded-For: 100.64.0.9"]), 403)
check("plain loopback still works", status("/api/status", host="127.0.0.1:%d" % PORT, login=None), 200)
check("a login header on a loopback request from a local browser stays local only with no proxy header", status("/api/status", host="bulletfarm.localhost:%d" % PORT, login=None), 200)

st, hd, body = request("/")
check("the page is served with a doctor token", b'name="doctor-token" content="' in body and b"__DOCTOR_TOKEN__" not in body, True)
check("the CSP allows the secure socket of that host", ("wss://" + HOST) in hd.get("content-security-policy", ""), True)
st, hd, body = request("/", host="127.0.0.1:%d" % PORT, login=None)
check("the loopback CSP does not name the host", HOST in hd.get("content-security-policy", ""), False)
st, hd, body = request("/api/config")
cfg = json.loads(body)
check("/api/config says it is read-only here", (cfg.get("remote") or {}).get("read_only"), True)
check("no option can be edited on the phone", sorted({o["edit"]["mode"] for p in cfg["projects"] for o in p["options"]}), ["readonly"])
check("the Config tab says why", "phone" in cfg["projects"][0]["edit"]["factory"]["reason"], True)
st, hd, body = request("/api/config", host="127.0.0.1:%d" % PORT, login=None)
check("/api/config on loopback has no remote block", json.loads(body).get("remote"), None)

# ---- the WebSocket
check("upgrade with the right login and origin", status("/ws", upgrade=True, origin="https://" + HOST), 101)
check("upgrade without a login", status("/ws", login=None, upgrade=True, origin="https://" + HOST), 403)
check("upgrade with a different login", status("/ws", login="someone@example.com", upgrade=True, origin="https://" + HOST), 403)
check("upgrade with no Origin", status("/ws", upgrade=True), 403)
check("upgrade with a foreign Origin", status("/ws", upgrade=True, origin="https://evil.example"), 403)
check("upgrade with an http Origin", status("/ws", upgrade=True, origin="http://" + HOST), 403)
check("upgrade with a loopback Origin on the tailnet Host", status("/ws", upgrade=True, origin="http://127.0.0.1:%d" % PORT), 403)
check("upgrade on loopback with the tailnet Origin", status("/ws", host="127.0.0.1:%d" % PORT, login=None, upgrade=True, origin="https://" + HOST), 403)
check("another path is not upgraded", status("/other", upgrade=True, origin="https://" + HOST), 404)


def phone(**kw):
    """A WebSocket the way serve forwards it: the proxy's Host and login, and a browser's Origin."""
    sock = socket.create_connection(("127.0.0.1", PORT), timeout=5)
    sock.settimeout(None)  # the library's Host comes from the address: name the tailnet host there
    return connect("ws://%s/ws" % HOST, sock=sock, open_timeout=5, origin="https://" + HOST,
                   additional_headers={"Tailscale-User-Login": LOGIN}, **kw)


def until(ws, pred, timeout=6.0):
    end = time.time() + timeout
    while time.time() < end:
        try:
            m = json.loads(ws.recv(timeout=max(0.05, end - time.time())))
        except TimeoutError:
            return None
        if pred(m):
            return m
    return None


st, hd, body = request("/")
token = body.decode().split('name="doctor-token" content="')[1].split('"')[0]
with phone() as ws:
    first = until(ws, lambda m: m.get("type") in ("status", "live", "doctor"))  # pushed with no request
    check("the phone gets live pushes", first is not None, True)
    check("the phone can run the doctor", True, True)
    ws.send(json.dumps({"type": "doctor_run", "token": token, "project": "all"}))
    done = until(ws, lambda m: m.get("type") == "doctor" and not m["state"]["running"] and (m["state"]["result"] or {}).get("exit") == 0, 10)
    check("the doctor ran from the phone", done is not None, True)
    for kind in ("config_save", "config_preview", "config_browse"):
        ws.send(json.dumps({"type": kind, "id": 5, "token": token, "project": "loc", "factory": {"limits.tick_seconds": 300},
                            "scope": "repo", "path": ""}))
        r = until(ws, lambda m: m.get("type") == "config_result")
        check("%s from the phone is refused" % kind, (r or {}).get("ok"), False)
        check("%s says why" % kind, "phone" in " ".join((r or {}).get("problems") or []), True)
    ws.send(json.dumps({"type": "config_save", "id": 6, "token": "wrong", "project": "loc"}))
    r = until(ws, lambda m: m.get("type") == "config_result")
    check("a save with a wrong token is refused as a phone save too", "phone" in " ".join((r or {}).get("problems") or []), True)
check("no confirmation prompt was raised", os.path.exists(AUTH), False)
check("nothing was written to the config", "tick_seconds" in open(os.path.join(DIR, "factory.yaml")).read(), False)

print("remote-test: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
