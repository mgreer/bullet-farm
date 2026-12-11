#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["websockets>=13,<17"]
# ///
"""The client of scripts/test-dashboard-setup.sh (BUL-75): drives the setup page's API of a dashboard the shell test started on
a Mac with no project (a throwaway home, stubs for the Keychain, launchd, Linear and GitHub):

    setup-test.py PORT DIR REPO

DIR holds the stand-in for the macOS prompt (auth.log: one line per prompt; mode: `ok` or `deny`). REPO is the fixture project
(a git repository with an origin and no factory.yaml). Prints `FAIL: ...` per failed check and `setup-test: N passed, M failed`."""
import json
import os
import re
import subprocess
import sys
import time
import urllib.request

from websockets.sync.client import connect

PORT, DIR, REPO = int(sys.argv[1]), sys.argv[2], sys.argv[3]
OWN = "http://127.0.0.1:%d" % PORT
AUTH = os.path.join(DIR, "auth.log")
HOST, LOGIN = "mac-studio.tail1234.ts.net", "owner@example.com"
passed = failed = 0
_id = 0


def check(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
    else:
        failed += 1
        print("FAIL: %s: want %r, got %r" % (name, want, got))


def auth_calls():
    try:
        return [x for x in open(AUTH, encoding="utf-8").read().splitlines() if x]
    except OSError:
        return []


def set_mode(m):
    with open(os.path.join(DIR, "mode"), "w") as f:
        f.write(m)


def git(*a):
    return subprocess.run(["git", "-C", REPO] + list(a), capture_output=True, text=True).stdout


page = urllib.request.urlopen(OWN + "/").read().decode()
TOKEN = re.search(r'name="doctor-token" content="([^"]+)"', page).group(1)
ws = connect("ws://127.0.0.1:%d/ws" % PORT, origin=OWN, open_timeout=5)
messages = []


def ask(kind, sock=None, **body):
    """One setup message and its reply; every other message that arrives meanwhile is kept in `messages`."""
    global _id
    sock = sock or ws
    _id += 1
    msg = dict({"type": kind, "id": _id, "token": TOKEN}, **body)
    sock.send(json.dumps(msg))
    end = time.time() + 60
    while time.time() < end:
        try:
            m = json.loads(sock.recv(timeout=max(0.1, end - time.time())))
        except TimeoutError:
            break
        if m.get("type") == "config_result" and m.get("id") == _id:
            return m
        messages.append(m)
    return {"ok": None, "problems": ["no reply"]}


def wait_run(timeout=120):
    """The last setup_run state once a run has finished."""
    end = time.time() + timeout
    while time.time() < end:
        for m in reversed(messages):
            if m.get("type") == "setup_run" and not m["state"]["running"] and m["state"]["result"]:
                return m["state"]
        try:
            messages.append(json.loads(ws.recv(timeout=1)))
        except TimeoutError:
            pass
    return None


VALUES = {"name": "Demo", "slug": "demo", "github": "owner/demo", "team_key": "DMO", "owner": "Pat Doe",
          "branch_prefix": "demo/dmo-", "default_branch": "main", "install": "npm ci", "test": "npm test", "lint": ""}

# ---- refused: no token, a wrong token, a foreign origin, Tailscale, a cancelled prompt. None of them writes anything.
r = ask("setup_state", token=None)
check("setup_state without a token is refused", (r["ok"], "token" in " ".join(r["problems"])), (False, True))
r = ask("setup_run", token="wrong", folder=REPO, values=VALUES)
check("setup_run with a wrong token is refused", (r["ok"], "token" in " ".join(r["problems"])), (False, True))
check("no prompt was raised for those", auth_calls(), [])
try:
    connect("ws://127.0.0.1:%d/ws" % PORT, origin="http://evil.example", open_timeout=5).close()
    refused = False
except Exception:
    refused = True
check("a WebSocket from a foreign origin is refused", refused, True)
import socket


def tailnet(host=HOST, port=None):
    """A WebSocket the way tailscale serve forwards it: the tailnet Host, the owner's login and a browser's Origin."""
    sock = socket.create_connection(("127.0.0.1", PORT), timeout=5)
    sock.settimeout(None)
    return connect("ws://%s%s/ws" % (host, ":%d" % port if port else ""), sock=sock, open_timeout=5, origin="https://" + host,
                   additional_headers={"Tailscale-User-Login": LOGIN})


try:
    tailnet(port=8080).close()
    refused = False
except Exception:
    refused = True
check("a WebSocket on the tailnet name with the wrong port is refused", refused, True)
phone = tailnet()
for kind in ("setup_state", "setup_browse", "setup_detect", "setup_preview", "setup_run"):
    r = ask(kind, sock=phone, folder=REPO, values=VALUES, path="")
    check("%s over Tailscale is refused" % kind, (r["ok"], "only available at the factory Mac" in " ".join(r["problems"])), (False, True))
seen = []
try:
    while True:
        seen.append(json.loads(phone.recv(timeout=1)).get("type"))
except TimeoutError:
    pass
check("a phone is never shown a setup run", [t for t in seen if t in ("setup_run", "setup_line")], [])
phone.close()
check("no prompt was raised over Tailscale", auth_calls(), [])
check("Tailscale wrote nothing in the project", os.path.exists(os.path.join(REPO, "factory.yaml")), False)

set_mode("deny")
r = ask("setup_run", folder=REPO, values=VALUES)
check("a cancelled prompt refuses the run", (r["ok"], "cancelled" in " ".join(r["problems"])), (False, True))
check("the prompt named the folder and the commands", [REPO in c and "npm ci" in c and "npm test" in c for c in auth_calls()], [True])
check("a cancelled prompt wrote nothing", (os.path.exists(os.path.join(REPO, "factory.yaml")), os.path.exists(os.path.join(REPO, ".claude"))), (False, False))
set_mode("ok")

# ---- the page's reads
r = ask("setup_state")
check("state lists the prerequisites", (r["ok"], any(p["name"] == "git" and p["ok"] for p in r["prereqs"])), (True, True))
check("a missing tool comes with its fix", all(p["fix"] for p in r["prereqs"] if not p["ok"] and not p.get("optional")), True)
check("no project yet", r["projects"], [])
r = ask("setup_browse", path=os.path.dirname(REPO))
check("browse lists the project folder as a git folder", [d for d in r["dirs"] if d["name"] == os.path.basename(REPO)], [{"name": os.path.basename(REPO), "git": True}])
r = ask("setup_browse", path="/etc")
check("browse refuses a folder outside home", r["ok"], False)
r = ask("setup_detect", folder="/nonexistent-folder")
check("detect says a folder that is not there is not", r["ok"], False)
r = ask("setup_detect", folder=REPO)
check("detect fills the form", (r["ok"], r["detected"]["slug"], r["detected"]["github"], r["detected"]["commands"]["kind"]), (True, os.path.basename(REPO), "owner/demo", "node"))
check("detect shows the Linear state and the command to add a missing key", (r["linear"]["read_key"]["found"], "security add-generic-password -s" in r["linear"]["app_key"]["command"]), (True, True))
check("detect asks for the one credential: the app's client ID and secret", (r["linear"]["credentials"]["service"].endswith("-linear-app-client"), r["linear"]["credentials"]["service"] in r["linear"]["credentials"]["command"], r["linear"]["credentials"]["found"]), (True, True, True))
check("detect never returns a key", "key-for-" in json.dumps(r), False)
r = ask("setup_preview", folder=REPO, values=dict(VALUES, name=""))
check("preview checks the form", (r["ok"], "name is needed." in r["problems"]), (False, True))
r = ask("setup_preview", folder=REPO, values=dict(VALUES, slug="Bad Slug; rm -rf /"))
check("a bad value never reaches a command", (r["ok"], any("slug" in p for p in r["problems"])), (False, True))
r = ask("setup_preview", folder=REPO, values=VALUES)
check("preview shows the config with the commands", (r["ok"], "slug: \"demo\"" in r["config"], "npm test" in r["config"]), (True, True, True))
check("preview lists the files and which to commit", ([f["path"] for f in r["files"]][:2], "factory.yaml" in r["commit"]), (["factory.yaml", ".claude/hooks/block-main-push.sh"], True))
check("preview wrote nothing and asked nothing", (os.path.exists(os.path.join(REPO, "factory.yaml")), auth_calls()), (False, auth_calls()[:1]))

# ---- the run: init, then the doctor, to a passing doctor
r = ask("setup_run", folder=REPO, values=VALUES)
check("a confirmed run starts", r["ok"], True)
state = wait_run()
check("the run finished", state is not None, True)
res = (state or {}).get("result") or {}
for x in (state or {}).get("lines", []):
    if x["level"] in ("fail", "fix"):
        print("     doctor: " + x["text"])
check("init exited 0 and the doctor passed", (res.get("init_exit"), res.get("doctor_exit"), res.get("failed")), (0, 0, 0))
check("the doctor ran all thirteen checks", res.get("passed"), 13)
check("the run's output has init's steps and the doctor", ("1. wrote a starter" in "\n".join(x["text"] for x in state["lines"]), any(x["level"] == "ok" for x in state["lines"])), (True, True))
check("the page is told which files to commit", sorted(res.get("commit") or []), sorted(["factory.yaml", ".claude/hooks/block-main-push.py", ".claude/hooks/block-main-push.sh", ".claude/hooks/post-edit-format.sh", ".claude/hooks/stop-run-tests.sh", ".claude/settings.json"]))
check("the project's config has what the form said", subprocess.run(["yq", ".commands.install[0]", os.path.join(REPO, "factory.yaml")], capture_output=True, text=True).stdout.strip(), "npm ci")
check("nothing was committed", (git("log", "--format=%s").strip(), git("status", "--porcelain", "--", "factory.yaml").strip()), ("init", "?? factory.yaml"))
check("the output never has a key", any("key-for-" in x["text"] for x in state["lines"]), False)

# ---- again, on a project that is set up: it changes nothing
def snapshot():
    return {k: open(os.path.join(REPO, k), "rb").read() for k in ("factory.yaml", ".claude/settings.json", ".claude/hooks/block-main-push.sh")}, git("status", "--porcelain")
before = snapshot()
r = ask("setup_detect", folder=REPO)
check("detect on a set-up project says the config exists", (r["ok"], r["config_exists"]), (True, True))
r = ask("setup_preview", folder=REPO, values={})
check("preview needs no form for a set-up project", (r["ok"], [f["action"] for f in r["files"] if f["commit"]]), (True, []))
messages.clear()
r = ask("setup_run", folder=REPO, values={})
state = wait_run()
res = (state or {}).get("result") or {}
check("run again: init and the doctor still pass", (r["ok"], res.get("init_exit"), res.get("doctor_exit")), (True, 0, 0))
check("run again changed no file", snapshot(), before)

print("setup-test: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
