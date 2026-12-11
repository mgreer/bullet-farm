#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["websockets>=13,<17"]
# ///
"""Runs the doctor button once (BUL-44) and prints what came back, as JSON: {"lines": [...], "result": {...}}.

    doctor-engine-test.py PORT

The dashboard was started without FACTORY_DASHBOARD_DOCTOR, so the script it runs is the real lookup of the engine clone."""
import json
import re
import sys
import time
import urllib.request

from websockets.sync.client import connect

PORT = int(sys.argv[1])
OWN = "http://127.0.0.1:%d" % PORT
page = urllib.request.urlopen(OWN + "/").read().decode()
token = re.search(r'name="doctor-token" content="([^"]+)"', page).group(1)
with connect("ws://127.0.0.1:%d/ws" % PORT, origin=OWN, open_timeout=5) as ws:
    try:  # what a new tab is sent first, including the last result of an earlier run
        while True:
            ws.recv(timeout=0.7)
    except TimeoutError:
        pass
    ws.send(json.dumps({"type": "doctor_run", "token": token, "project": "all"}))
    end = time.time() + 15
    while time.time() < end:
        try:
            m = json.loads(ws.recv(timeout=2))
        except TimeoutError:
            continue
        if m.get("type") == "doctor" and not m["state"]["running"] and m["state"]["result"] is not None:
            print(json.dumps({"lines": [x["text"] for x in m["state"]["lines"]], "result": m["state"]["result"]}))
            sys.exit(0)
        if m.get("type") == "doctor_notice":
            print(json.dumps({"notice": m["text"]}))
            sys.exit(0)
print(json.dumps({"timeout": True}))
sys.exit(1)
