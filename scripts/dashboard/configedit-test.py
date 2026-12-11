#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["websockets>=13,<17"]
# ///
"""Unit checks of scripts/dashboard/configedit.py that need no server (BUL-52): the folder picker and path checks against
symlinks, and that every key the Config tab shows is either editable or locked. Prints `FAIL: ...` per failed check and
`ws-test: N passed, M failed`."""
import importlib.util
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import configedit as ce  # noqa: E402

passed = failed = 0


def check(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
    else:
        failed += 1
        print("FAIL: %s: want %r, got %r" % (name, want, got))


with tempfile.TemporaryDirectory() as t:
    t = os.path.realpath(t)
    root, outside = os.path.join(t, "repo"), os.path.join(t, "outside")
    os.makedirs(os.path.join(root, "docs", "deep"))
    os.makedirs(os.path.join(root, ".git"))
    os.makedirs(outside)
    open(os.path.join(root, "docs", "a.md"), "w").write("SECRET-CONTENT")
    open(os.path.join(outside, "secret.txt"), "w").write("SECRET-CONTENT")
    os.symlink(outside, os.path.join(root, "out-link"))                       # a folder link that leaves
    os.symlink(os.path.join(outside, "secret.txt"), os.path.join(root, "docs", "file-link"))  # a file link that leaves
    os.symlink(os.path.join(root, "docs"), os.path.join(root, "docs-link"))    # a link that stays inside
    os.symlink("..", os.path.join(root, "docs", "up"))                         # a link to the parent, which is still inside

    r = ce.browse(root, "")
    check("the root lists its entries", sorted(e["name"] for e in r["entries"]), ["docs", "docs-link"])
    check(".git is not listed", ".git" in [e["name"] for e in r["entries"]], False)
    check("a link leaving the root is not listed", "out-link" in [e["name"] for e in r["entries"]], False)
    check("a link inside the root is listed as a folder", {e["name"]: e["dir"] for e in r["entries"]}["docs-link"], True)
    r = ce.browse(root, "docs")
    check("a file link that leaves is not listed", sorted(e["name"] for e in r["entries"]), ["a.md", "deep", "up"])
    check("no entry carries contents", "SECRET-CONTENT" in str(r), False)
    for rel in ("out-link", "out-link/x", "..", "docs/..", "../outside", "/etc", "~", "docs/../../outside", "docs/a.md", "nope", "\x00"):
        check("browse %r is refused" % rel, "error" in ce.browse(root, rel), True)
    check("a link to the parent inside the root works", "error" in ce.browse(root, "docs/up/docs"), False)
    check("browsing a root that is not there", "error" in ce.browse(os.path.join(t, "none"), ""), True)

    check("a path inside the repository is fine", ce.path_problem("repo", "docs/a.md", root), None)
    check("a path that does not exist yet is fine", ce.path_problem("repo", "docs/new/file.md", root), None)
    for v in ("/etc/passwd", "~/x", "../outside", "docs/../../outside", "out-link", "out-link/secret.txt", "docs/file-link", "", "a\x00b"):
        check("repo path %r is refused" % v, bool(ce.path_problem("repo", v, root)), True)
    check("a repository that is not there refuses repo paths", bool(ce.path_problem("repo", "docs", os.path.join(t, "none"))), True)
    home = os.path.expanduser("~")
    check("home: ~/x is fine", ce.path_problem("home", "~/some-folder", None), None)
    check("home: an absolute path inside home is fine", ce.path_problem("home", os.path.join(home, "x"), None), None)
    for v in ("/etc", "/", "~/../x", "relative/path", "~/x/../../y"):
        check("home path %r is refused" % v, bool(ce.path_problem("home", v, None)), True)
    os.symlink("/etc", os.path.join(t, "homelink"))
    check("inside() follows links", ce.inside(root, os.path.join(root, "out-link", "x")), False)

# every key the Config tab shows is editable or locked, so a new key is a decision, not an accident
spec = importlib.util.spec_from_file_location("dash", os.path.join(HERE, "..", "factory-dashboard.py"))
dash = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dash)
keys = [k for ks in dash.CONFIG_KEYS.values() for k in ks.split()]
undecided = [k for k in keys if k not in ce.EDITABLE and not ce.locked_reason(k)]
check("every shown key is editable or locked", undecided, [])
check("no key is both", [k for k in ce.EDITABLE if ce.locked_reason(k)], [])
check("every editable key is one the tab shows", [k for k in ce.EDITABLE if k not in keys], [])
for k in ("project.slug", "repo_path", "github", "default_branch", "branch_prefix"):
    check("identity key %s is locked" % k, bool(ce.locked_reason(k if "." in k else "project." + k)), True)
for k in ("tracker.kind", "tracker.api_url", "tracker.team_key", "tracker.key_keychain_service", "tracker.app_keychain_service",
          "tracker.statuses.done", "tracker.labels.auto_merge", "people.owner.name", "commands.dev.cmd", "commands.env", "workspace.hooks.before_run",
          "notify.command", "paths.claude_bin", "paths.state_dir", "paths.log_dir", "paths.launchd_prefix", "paths.launchd_path", "prompts.dir",
          "prompts.sweep", "ci.required_check", "ci.ready_red_conclusions", "ci.upkeep_failed_conclusions", "projects.yaml"):
    check("%s is locked" % k, bool(ce.locked_reason(k)), True)
check("the effort is the orchestrator's only", [k for k in ce.MODEL_KEYS if k.endswith(".effort")], ["models.roles.orchestrator.effort"])
check("every automation key asks for its own prompt", all(s.get("automation") for k, s in ce.EDITABLE.items() if k.startswith("automation.")), True)
check("every key that needs a reinstall is flagged", all(ce.EDITABLE[k].get("reinstall") for k in ce.REINSTALL), True)

# the confirmation: a stand-in that confirms, one that refuses, and a prompt that is not there all behave as they should
with tempfile.TemporaryDirectory() as t:
    yes, no = os.path.join(t, "yes.sh"), os.path.join(t, "no.sh")
    open(yes, "w").write("#!/bin/bash\nexit 0\n")
    open(no, "w").write("#!/bin/bash\nexit 1\n")
    os.chmod(yes, 0o755)
    os.chmod(no, 0o755)
    for stub, want in ((yes, True), (no, False), (os.path.join(t, "missing"), False)):
        os.environ["FACTORY_DASHBOARD_AUTH"] = stub
        check("confirm with %s" % os.path.basename(stub), ce.Editor.confirm("x")[0], want)
    os.environ.pop("FACTORY_DASHBOARD_AUTH")

print("ws-test: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
