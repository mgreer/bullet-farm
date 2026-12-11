#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["websockets>=13,<17"]
# ///
"""The config-editing half of scripts/test-factory-dashboard.sh (BUL-52). Talks to a dashboard the shell test started with a
registry of two projects (loc: a local factory.yaml; trk: a factory.yaml tracked in git) and a stand-in for the macOS prompt
(FACTORY_DASHBOARD_AUTH):

    config-edit-test.py PORT DIR

DIR holds loc's factory.yaml (DIR/factory.yaml), its state folder (DIR/state-loc), the stand-in's files (auth.log: one line per
prompt; mode: `ok` or `deny`) and a folder outside the repository (DIR/outside). Prints `FAIL: ...` per failed check and
`ws-test: N passed, M failed`; exits 1 on a failure."""
import glob
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.request

from websockets.sync.client import connect

PORT, DIR = int(sys.argv[1]), sys.argv[2]
OWN = "http://127.0.0.1:%d" % PORT
FILE = os.path.join(DIR, "factory.yaml")
STATE = os.path.join(DIR, "state-loc")
MODELS = os.path.join(STATE, "models.local.yaml")
AUTH = os.path.join(DIR, "auth.log")
passed = failed = 0
_id = 0


def check(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
    else:
        failed += 1
        print("FAIL: %s: want %r, got %r" % (name, want, got))


def text(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def auth_calls():
    try:
        return [x for x in text(AUTH).splitlines() if x]
    except OSError:
        return []


def set_mode(m):
    with open(os.path.join(DIR, "mode"), "w") as f:
        f.write(m)


page = urllib.request.urlopen(OWN + "/").read().decode()
TOKEN = re.search(r'name="doctor-token" content="([^"]+)"', page).group(1)
ws = connect("ws://127.0.0.1:%d/ws" % PORT, origin=OWN, open_timeout=5)


def ask(kind, **body):
    """Send one config message and return its reply."""
    global _id
    _id += 1
    msg = dict({"type": kind, "id": _id, "token": TOKEN, "project": "loc"}, **body)
    ws.send(json.dumps(msg))
    end = time.time() + 20
    while time.time() < end:
        try:
            m = json.loads(ws.recv(timeout=max(0.1, end - time.time())))
        except TimeoutError:
            break
        if m.get("type") == "config_result" and m.get("id") == _id:
            return m
    return {"ok": None, "problems": ["no reply"]}


def config(project="loc"):
    c = json.load(urllib.request.urlopen(OWN + "/api/config"))
    return next(p for p in c["projects"] if p["slug"] == project)


def edit_of(p, key):
    return next(o["edit"] for o in p["options"] if key in (o["key"], o["edit"].get("key")))


def version(p, which="factory"):
    return p["edit"][which]["version"]


def save(changes, which="factory", base=None, kind="config_save", project="loc"):
    p = config(project)
    return ask(kind, file=which, base=base if base is not None else version(p, which), changes=changes, project=project)


# ---- what the page is told about each option
p = config()
check("a plain number is an editable int with a minimum", [edit_of(p, "limits.tick_seconds")[k] for k in ("mode", "type", "min")], ["edit", "int", 1])
check("the tick interval needs a reinstall", edit_of(p, "limits.tick_seconds").get("reinstall"), True)
check("a switch", edit_of(p, "notify.enabled")["type"], "bool")
check("the merge method is a dropdown", edit_of(p, "automation.merge.method")["choices"], ["squash", "merge", "rebase"])
check("an automation key says so", edit_of(p, "automation.merge.enabled").get("automation"), True)
check("a repository file is a path in the repository", [edit_of(p, "project.rules_file")[k] for k in ("type", "scope")], ["path", "repo"])
for k in ("project.slug", "tracker.team_key", "commands.install", "workspace.hooks.after_run", "notify.command", "paths.state_dir",
          "prompts.dir", "ci.required_check", "ci.ready_red_conclusions", "tracker.labels.watcher", "people.owner.name", "paths.claude_bin"):
    check("%s is locked, with a reason" % k, (edit_of(p, k)["mode"], bool(edit_of(p, k).get("reason"))), ("locked", True))
check("an orchestrator model is a dropdown", edit_of(p, "models.roles.orchestrator.model")["choices"][0], "claude-opus-5-5")
check("effort is for the orchestrator only", [o["key"] for o in p["options"] if o["key"].endswith(".effort")], ["models.roles.orchestrator.effort"])
check("the key tab's model row edits the same key", [o["edit"]["key"] for o in p["options"] if o["key"] == "models.orchestrator"], ["models.roles.orchestrator.model"])
t = config("trk")
check("a file on origin/main is editable, saved by a pull request", (edit_of(t, "limits.tick_seconds")["mode"], edit_of(t, "limits.tick_seconds")["pr"], t["edit"]["factory"]["mode"]), ("edit", True, "pr"))
check("a local file is not saved by a pull request", (edit_of(p, "limits.tick_seconds")["pr"], p["edit"]["factory"]["mode"]), (False, "local"))
check("but a locked key there still says locked", edit_of(t, "project.slug")["mode"], "locked")
check("models are still editable for it", edit_of(t, "models.roles.implementer.model")["mode"], "edit")

# ---- the token
before = text(FILE)
r = ask("config_save", token="wrong", file="factory", base=version(p), changes={"limits.tick_seconds": 90})
check("a wrong token is refused", (r["ok"], text(FILE) == before), (False, True))
r = ask("config_save", token=None, file="factory", base=version(p), changes={"limits.tick_seconds": 90})
check("no token is refused", (r["ok"], text(FILE) == before), (False, True))
check("no prompt was raised for a refused request", auth_calls(), [])
r = ask("config_browse", token="wrong", scope="repo", path="")
check("browsing needs the token too", r.get("entries"), None)

# ---- preview writes nothing and asks nothing
r = save({"limits.tick_seconds": 90, "notify.enabled": False}, kind="config_preview")
check("preview is ok", r["ok"], True)
check("preview shows old and new", sorted((c["key"], c["old"], c["new"]) for c in r["changes"]), [("limits.tick_seconds", 120, 90), ("notify.enabled", True, False)])
check("preview names the key that needs a reinstall", [x["key"] for x in r["reinstall"]], ["limits.tick_seconds"])
check("preview wrote nothing and asked nothing", (text(FILE) == before, auth_calls()), (True, []))

# ---- locked, unknown and invalid values are refused, and nothing is written
for key, value, why in [("project.slug", "evil", "locked"), ("tracker.team_key", "X", "locked"), ("commands.install", ["rm -rf /"], "locked"),
                        ("workspace.hooks.after_run", "x", "locked"), ("notify.command", "x", "locked"), ("paths.state_dir", "/tmp/x", "locked"),
                        ("ci.required_check", "x", "locked"), ("prompts.dir", "x", "locked"), ("tracker.labels.auto_merge", "x", "locked"),
                        ("people.owner.name", "x", "locked"), ("paths.claude_bin", "/bin/sh", "locked"), ("not.a.key", 1, "not a key"),
                        ("limits.tick_seconds.x", 1, "not a key"), ("models.roles.implementer.model", "claude-opus-5-5", "not a key"),
                        ("limits..x", 1, "not a config key"), ("limits.tick_seconds; x", 1, "not a config key")]:
    r = save({key: value})
    check("%s is refused (%s)" % (key, why), (r["ok"], any(why in x for x in r["problems"]), text(FILE) == before), (False, True, True))
for key, value in [("limits.tick_seconds", -5), ("limits.tick_seconds", "abc"), ("limits.tick_seconds", 0), ("limits.tick_seconds", 1.5),
                   ("limits.tick_seconds", True), ("notify.enabled", "yes"), ("automation.merge.method", "bogus"),
                   ("automation.merge.sizes", ["XL"]), ("project.rules_file", "/etc/passwd"), ("project.rules_file", "../outside/x"),
                   ("project.rules_file", "escape/x"), ("project.context_docs", ["ok.md", "../x"]),
                   ("sizes.caps_minutes", {"S": 0, "M": 1, "L": 1}),
                   ("sizes.caps_minutes", {"XL": 5}), ("tracker.bot_prefix", ""), ("areas", "not a list"), ("areas", ["a\nb"]),
                   ("limits.usage_limit_pattern", "a|"), ("limits.usage_limit_pattern", "("), ("limits.usage_limit_pattern", "*x"), ("limits.usage_limit_pattern", "x{2,1}")]:
    r = save({key: value})
    check("%s = %r is refused" % (key, value), (r["ok"], bool(r["problems"]), text(FILE) == before), (False, True, True))
r = save({"limits.tick_seconds": 90, "project.slug": "evil"})
check("one bad key stops the whole save", (r["ok"], text(FILE) == before, auth_calls()), (False, True, []))
r = save({"automation.merge.skip_patterns": ["("]})
check("the gate's loader rejects a bad pattern, so nothing is written",
      (r["ok"], any("regular expression" in x for x in r["problems"]), text(FILE) == before), (False, True, True))
check("and no prompt was raised for it", auth_calls(), [])
r = save({"limits.tick_seconds": 90}, base="0" * 64)
check("a stale version is refused", (r["ok"], any("changed since" in x for x in r["problems"]), text(FILE) == before), (False, True, True))

# ---- an ordinary save: a prompt, comments survive, a backup, a log line, a reinstall note
set_mode("deny")
r = save({"limits.tick_seconds": 90})
check("a cancelled prompt writes nothing", (r["ok"], text(FILE) == before, len(auth_calls())), (False, True, 1))
check("and says so", any("Not saved" in x for x in r["problems"]), True)
set_mode("ok")
r = save({"limits.tick_seconds": 90, "notify.enabled": False, "areas": ["backend", "web"], "project.rules_file": "CLAUDE.md",
          "project.context_docs": ["docs/x.md"], "sizes.caps_minutes": {"S": 30, "M": 60, "L": 120},
          "tracker.bot_prefix": "bot:"})
check("a save with a confirmed prompt works", r["ok"], True)
check("the prompt was raised once", len(auth_calls()), 2)
check("the reinstall note is in the result", sorted(x["key"] for x in r["reinstall"]), ["limits.tick_seconds"])
after = text(FILE)
check("the new value is in the file", bool(re.search(r"tick_seconds: 90\b", after)), True)
check("the comment on the changed line survived", "# how often the gate checks" in after, True)
check("a comment on its own line survived", "# Automation stays off until I say so." in after, True)
check("the top comment survived", after.startswith("# Local config for the edit test."), True)
check("key order is kept", after.index("project:") < after.index("tracker:") < after.index("limits:") < after.index("automation:"), True)
check("a backup of the old file was made", [text(f) for f in glob.glob(os.path.join(STATE, "config-backups", "factory.yaml.*.bak"))], [before])
log = [json.loads(x) for x in text(os.path.join(STATE, "config-changes.log")).splitlines()]
check("each change is logged", sorted((x["key"], x["old"], x["new"]) for x in log if x["key"] in ("limits.tick_seconds", "notify.enabled")),
      [("limits.tick_seconds", 120, 90), ("notify.enabled", True, False)])
p2 = config()
check("the page now reads the new value", edit_of(p2, "limits.tick_seconds")["current"], 90)
check("lists and maps were written as such", (edit_of(p2, "areas")["current"], edit_of(p2, "sizes.caps_minutes")["current"]),
      (["backend", "web"], {"S": 30, "M": 60, "L": 120}))

# ---- a symlinked factory.yaml stays a link; the real file it points to is what changes
REAL = os.path.join(DIR, "real-factory.yaml")
os.rename(FILE, REAL)
os.symlink(REAL, FILE)
r = save({"limits.max_issues_per_run": 4})
check("a save through a symlinked config works", (r["ok"], r["problems"]), (True, []))
check("the link survived and still points at the real file", (os.path.islink(FILE), os.path.realpath(FILE) == os.path.realpath(REAL)), (True, True))
check("the real file has the new value", bool(re.search(r"max_issues_per_run: 4\b", text(REAL))), True)
os.unlink(FILE)
os.rename(REAL, FILE)

# ---- the unlock lasts: an ordinary change needs no new prompt, an automation change always does
n = len(auth_calls())
r = save({"limits.max_issues_per_run": 2})
check("within 10 minutes of a confirmation another save needs no prompt", (r["ok"], len(auth_calls())), (True, n))
r = save({"automation.merge.enabled": True})
check("an automation change is confirmed on its own, even when unlocked", (r["ok"], len(auth_calls())), (True, n + 1))
check("the prompt names the key", "automation.merge.enabled" in auth_calls()[-1], True)
set_mode("deny")
mid = text(FILE)
r = save({"automation.pickup.enabled": True})
check("a cancelled automation prompt writes nothing", (r["ok"], text(FILE) == mid, len(auth_calls())), (False, True, n + 2))
set_mode("ok")
r = save({"automation.pickup.enabled": True, "automation.merge.max_changed_lines": 100})
check("two automation changes are two prompts", (r["ok"], len(auth_calls())), (True, n + 4))
check("the automation values are in the file", bool(re.search(r"max_changed_lines: 100", text(FILE))) and "enabled: true" in text(FILE), True)

# ---- models: models.local.yaml, only what differs from the default
check("no override file yet", os.path.exists(MODELS), False)
p = config()
r = save({"models.roles.implementer.model": "claude-sonnet-5-5"}, which="models")
check("choosing the default writes nothing", (r["ok"], os.path.exists(MODELS)), (False, False))
r = save({"models.roles.implementer.model": "claude-haiku-5-5"}, which="models", kind="config_preview")
check("preview of a model change", (r["ok"], r["changes"]), (True, [{"key": "models.roles.implementer.model", "old": "claude-sonnet-5-5", "new": "claude-haiku-5-5"}]))
r = save({"models.roles.implementer.model": "claude-haiku-5-5", "models.roles.orchestrator.effort": "high"}, which="models")
check("a model and the orchestrator's effort are saved", (r["ok"], os.path.exists(MODELS)), (True, True))
check("only the differing keys are in the file", re.sub(r"\s+", " ", text(MODELS)).strip(),
      "roles: implementer: model: claude-haiku-5-5 orchestrator: effort: high")
p = config()
check("the page shows the override", (edit_of(p, "models.roles.implementer.model")["current"], edit_of(p, "models.roles.implementer.model")["override"]), ("claude-haiku-5-5", True))
check("and the default to reset to", edit_of(p, "models.roles.implementer.model")["default"], "claude-sonnet-5-5")
for key, value in [("models.roles.reviewer.model", "gpt-5"), ("models.roles.orchestrator.effort", "extreme"), ("models.roles.nobody.model", "claude-haiku-5-5"),
                   ("models.roles.reviewer.effort", "high"), ("models.roles.reviewer.profile", "x")]:
    r = save({key: value}, which="models")
    check("%s = %r is refused" % (key, value), r["ok"], False)
r = save({"models.roles.reviewer.model": "claude-sonnet-4-6"}, which="models")
check("two sonnet models in one run would stop every run, so it is refused", (r["ok"], any("one model per family" in x for x in r["problems"])), (False, True))
r = save({"limits.tick_seconds": 100}, which="models")
check("a factory key cannot go in the models file", r["ok"], False)
r = save({"models.roles.implementer.model": None}, which="models")
check("reset to default", r["ok"], True)
check("the file keeps only the effort", re.sub(r"\s+", " ", text(MODELS)).strip(), "roles: orchestrator: effort: high")
r = save({"models.roles.orchestrator.effort": None}, which="models")
check("resetting the last key removes the file (the gate rejects an empty one)", (r["ok"], os.path.exists(MODELS)), (True, False))
check("the model backups are kept", len(glob.glob(os.path.join(STATE, "config-backups", "models.local.yaml.*.bak"))) >= 2, True)
r = save({"models.roles.implementer.model": "claude-haiku-5-5"}, which="models", base="0" * 64)
check("a stale models file version is refused", r["ok"], False)
r = save({"models.roles.implementer.model": "claude-haiku-5-5"}, which="models", project="trk")
check("models can be saved for a project whose factory.yaml is tracked", r["ok"], True)

# ---- a factory.yaml on origin/main is changed by a pull request (BUL-53); the checkout is never touched
GHLOG = os.path.join(DIR, "gh.log")
ORIGIN = os.path.join(DIR, "origin.git")
TRK = os.path.join(DIR, "trk")
check("no gh call came from any local or models save", os.path.exists(GHLOG), False)


def sh(*cmd):
    return subprocess.run(cmd, capture_output=True, text=True, env={k: v for k, v in os.environ.items() if not k.startswith("GIT_")}).stdout.strip()


def origin_branches():
    return sh("git", "-C", ORIGIN, "for-each-ref", "--format=%(refname)", "refs/heads")


def checkout_state():
    return [sh("git", "-C", TRK, "rev-parse", "HEAD"), sh("git", "-C", TRK, "status", "--porcelain"), sh("git", "-C", TRK, "branch", "--format=%(refname)"),
            sh("git", "-C", TRK, "worktree", "list"), sh("git", "-C", TRK, "stash", "list"), text(os.path.join(TRK, "factory.yaml"))]


def leftovers():
    return sorted(glob.glob(os.path.join(tempfile.gettempdir(), "bf-dashboard-*")))


def gh_calls():
    return [x for x in text(GHLOG).splitlines() if x] if os.path.exists(GHLOG) else []


tf = os.path.join(TRK, "factory.yaml")
state0, left0, branches0 = checkout_state(), leftovers(), origin_branches()
r = save({"limits.tick_seconds": 90}, which="factory", project="trk", kind="config_preview")
check("a preview for a tracked file is ok and writes nothing", (r["ok"], [c["key"] for c in r["changes"]], origin_branches() == branches0), (True, ["limits.tick_seconds"], True))
check("a preview only reads pull requests", [c.split()[1] for c in gh_calls()], ["list"])

hook = os.path.join(ORIGIN, "hooks", "pre-receive")
with open(hook, "w") as f:
    f.write("#!/bin/sh\necho 'push refused by the stand-in origin' >&2\nexit 1\n")
os.chmod(hook, 0o755)
r = save({"limits.tick_seconds": 90}, which="factory", project="trk")
check("a failed push shows the reason", (r["ok"], any("Could not push" in x and "push refused by the stand-in origin" in x for x in r["problems"])), (False, True))
check("a failed push leaves no worktree, no scratch folder, no branch and no pull request",
      (checkout_state() == state0, leftovers() == left0, origin_branches() == branches0, any(c.startswith("pr create") for c in gh_calls())), (True, True, True, False))
os.unlink(hook)

open(os.path.join(DIR, "gh-fail"), "w").close()
r = save({"limits.tick_seconds": 90}, which="factory", project="trk")
check("a failed gh call shows the reason", (r["ok"], any("stand-in failure" in x for x in r["problems"])), (False, True))
os.unlink(os.path.join(DIR, "gh-fail"))

n = len(gh_calls())
r = save({"limits.tick_seconds": 90, "notify.enabled": False}, which="factory", project="trk")
check("saving a tracked config opens a pull request", (r["ok"], r.get("pull_request", {}).get("url"), r.get("pull_request", {}).get("existing")),
      (True, "https://github.com/o/trk/pull/7", False))
check("gh was asked to open it against main", any(c.startswith("pr create --base main --head factory-dashboard/config-") for c in gh_calls()[n:]), True)
new = [b for b in origin_branches().splitlines() if b not in branches0.splitlines()]
check("one new branch is on origin", [b.startswith("refs/heads/factory-dashboard/config-") for b in new], [True])
if new:
    check("the pull request changes only factory.yaml", sh("git", "-C", ORIGIN, "diff", "--name-only", "main", new[0]), "factory.yaml")
    changed = sh("git", "-C", ORIGIN, "show", new[0] + ":factory.yaml")
    check("it holds the new values and keeps the comments", (bool(re.search(r"tick_seconds: 90 +# how often the gate checks", changed)), bool(re.search(r"notify:\s+enabled: false", changed))), (True, True))
    check("the default branch is untouched", sh("git", "-C", ORIGIN, "rev-parse", "main"), state0[0])
state1 = checkout_state()
check("the checkout is unchanged afterwards (its fetched origin ref apart)", state1, state0)
check("no scratch folder is left", leftovers(), left0)

with open(os.path.join(DIR, "gh-list"), "w") as f:
    json.dump([{"number": 7, "url": "https://github.com/o/trk/pull/7", "headRefName": "factory-dashboard/config-20990101-000000"}], f)
n = len(gh_calls())
before = origin_branches()
r = save({"limits.tick_seconds": 95}, which="factory", project="trk")
check("an open pull request from the dashboard is linked, not duplicated",
      (r["ok"], r.get("pull_request"), any("pr create" in c for c in gh_calls()[n:]), origin_branches() == before),
      (False, {"url": "https://github.com/o/trk/pull/7", "existing": True}, False, True))
os.unlink(os.path.join(DIR, "gh-list"))
check("the tracked file on disk was never written", text(tf), state0[5])

# ---- the folder picker stays inside its folder
r = ask("config_browse", scope="repo", path="")
names = {e["name"]: e["dir"] for e in r.get("entries", [])}
check("the repository's names are listed", ("CLAUDE.md" in names, names.get("docs"), ".git" in names), (True, True, False))
check("a link that leaves the repository is not listed", "escape" in names, False)
check("dot folders are listed", names.get(".github"), True)
r = ask("config_browse", scope="repo", path="docs")
check("a sub folder is listed", sorted(e["name"] for e in r["entries"]), ["notes", "x.md"])
for path in ("..", "../outside", "/", "/etc", "docs/../..", "escape", "escape/sub", "~"):
    r = ask("config_browse", scope="repo", path=path)
    check("browsing %r is refused" % path, ("error" in r, r.get("entries")), (True, None))
check("no file contents ever come back", "SECRET-CONTENT" in json.dumps(ask("config_browse", scope="repo", path="docs")), False)
check("an unknown scope is refused", "error" in ask("config_browse", scope="root", path=""), True)
r = ask("config_browse", project="nobody", scope="repo", path="")
check("an unknown project is refused", r.get("ok"), False)

ws.close()
print("ws-test: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
