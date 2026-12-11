"""Editing the config from the dashboard (BUL-52). Used by scripts/factory-dashboard.py; no web code here.

What can be written, and where:
  * A project's factory.yaml when it is a local file (not tracked in git): `yq -i` edits a copy, so comments and key order
    stay; the whole copy is checked with the gate's own loader (_factory_config_check in factory-config.sh); only then is it
    swapped in (atomic rename), with a backup of the old file in <state dir>/config-backups.
  * <state dir>/models.local.yaml: model per role and the orchestrator's effort, only the keys that differ from the default
    (factory-models.yaml). "Reset to default" deletes the key.
  * A project whose factory.yaml is on origin/<default branch> (the gate reads that copy): the same form opens a pull request
    that changes only factory.yaml. The commit is built in a temporary worktree from the freshly fetched origin/<default
    branch>; the project's checkout, its branches and the default branch are never touched, nothing is force-pushed or merged.
Nothing else is ever written. A key must be in EDITABLE; a key in LOCKED is refused with its reason; anything else is unknown.
The server never returns the contents of a file: a folder picker lists names inside one allowed root.
"""
import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
from datetime import datetime

UNLOCK_SECONDS = 600       # one confirmation unlocks the ordinary keys this long
CONFIRM_SECONDS = 120      # most a confirmation prompt may wait
BACKUPS_KEPT = 20
MAX_CHANGES = 60
MAX_TEXT = 500
MAX_LIST = 100
BROWSE_LIMIT = 500
PR_BRANCH_PREFIX = "factory-dashboard/config-"   # a pull request from the dashboard is one whose branch starts like this
NET_SECONDS = 90

# A fixed list of known Claude models. A subagent role (everything but the orchestrator) must be an opus, sonnet or haiku
# model, which is what the gate accepts (scripts/watcher-gate.sh); every model here is one of those.
KNOWN_MODELS = ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-sonnet-4-6"]
FAMILIES = ("opus", "sonnet", "haiku")
EFFORTS = ["low", "medium", "high", "xhigh", "max"]
ROLES = ["orchestrator", "implementer", "reviewer", "ui_reviewer", "verifier", "planner", "upkeep", "finish"]
SUBAGENTS = ["implementer", "reviewer", "ui_reviewer", "verifier", "planner"]
SIZES = ["S", "M", "L"]
MERGE_METHODS = ["squash", "merge", "rebase"]

# Keys that need `factory upgrade` (a reinstall) before the change takes effect: the interval or folder is baked into a job.
REINSTALL = {"limits.tick_seconds", "board.interval_seconds", "dashboard.port"}
REINSTALL_COMMAND = '"$BF_HOME/factory/bin/factory" upgrade'

# ---- what is editable: key -> field type. Types: bool, int (min), str, name (a file name), enum (choices), list,
# sizes (list of S/M/L), sizemap (S, M and L minutes), path and paths (scope: repo or home).
EDITABLE = {}


def _add(keys, **spec):
    for k in keys.split():
        EDITABLE[k] = dict(spec)


_add("project.name tracker.workspace_name tracker.app_name tracker.bot_prefix tracker.claim_text notify.title", type="str")
_add("limits.usage_limit_pattern", type="str", regex=True)
_add("tracker.workspace_url", type="str", empty=True)
_add("people.owner.short_name", type="str")
_add("tracker.projects areas automation.pickup.require_sections automation.merge.protected_paths "
     "automation.merge.skip_patterns", type="list")
_add("sizes.caps_minutes", type="sizemap", min=1)
_add("sizes.default_cap_minutes sizes.max_run_cap_minutes limits.tick_seconds limits.max_issues_per_run "
     "limits.stale_claim_seconds limits.relaunch_same_seconds limits.idle_kill_seconds limits.upkeep_cap_minutes "
     "limits.new_lock_grace_seconds limits.orphan_grace_seconds limits.backoff_default_seconds "
     "limits.backoff_max_reset_seconds limits.max_finish_attempts limits.max_upkeep_attempts limits.max_upkeep_prs "
     "limits.park_max_attempts limits.park_pause_seconds limits.state_file_max_records limits.gate_log_max_lines "
     "limits.gate_log_keep_lines limits.run_log_retention_days limits.run_log_keep_count limits.build_minutes "
     "limits.review_fix_minutes limits.review_rounds limits.ci_wait_minutes limits.tracker_read_timeout_seconds "
     "limits.tracker_write_timeout_seconds limits.git_net_low_speed_seconds limits.tracker_page_size "
     "limits.net_call_timeout_seconds limits.sleep_gap_seconds board.interval_seconds "
     "board.done_days board.stale_gate_seconds ui_review.max_screenshots ui_review.max_image_width "
     "ui_review.max_findings dashboard.port", type="int", min=1)
_add("limits.kill_grace_seconds limits.write_error_log_seconds automation.pickup.quiet_minutes "
     "automation.pickup.max_per_day automation.merge.wait_minutes automation.merge.max_changed_lines", type="int", min=0)
_add("limits.keep_awake_during_run automation.pickup.enabled automation.merge.enabled notify.enabled "
     "ui_review.enabled ui_review.blocking dashboard.enabled", type="bool")
_add("automation.pickup.sizes automation.merge.sizes", type="sizes")
_add("automation.merge.method", type="enum", choices=MERGE_METHODS)
_add("project.rules_file project.pr_template project.issue_template", type="path", scope="repo", pick="file")
_add("workspace.root", type="path", scope="repo", pick="dir")
_add("project.context_docs ui_review.design_docs", type="paths", scope="repo", pick="file")
for _k, _s in EDITABLE.items():
    if _k in REINSTALL:
        _s["reinstall"] = True
    if _k.startswith("automation."):
        _s["automation"] = True

# ---- what is shown but never writable, with the reason the page prints. A key matches itself and anything under it.
LOCKED = [
    ("project.slug project.repo_path project.github project.default_branch project.branch_prefix",
     "Identity: it names the project and its folders and branches. Change it with the installers."),
    ("tracker.kind tracker.api_url tracker.team_key tracker.key_keychain_service tracker.app_keychain_service "
     "tracker.statuses tracker.labels people.owner.name",
     "Tracker wiring: it must match the tracker and the Keychain exactly. Edit factory.yaml in a terminal."),
    ("commands workspace.hooks notify.command paths.claude_bin",
     "It runs a command on this Mac. Edit factory.yaml in a terminal."),
    ("paths.state_dir paths.log_dir paths.launchd_prefix paths.launchd_path prompts",
     "It moves state, logs, jobs or prompts. Change it with the installers."),
    ("ci.required_check ci.ready_red_conclusions ci.upkeep_failed_conclusions",
     "It weakens merge safety. Edit factory.yaml in a terminal."),
    ("dashboard.tailscale_host dashboard.tailscale_login",
     "It decides who can reach the dashboard from outside this Mac. Edit it in a terminal."),
    ("projects projects.yaml", "The registry is never edited from the page."),
]


def locked_reason(key):
    for keys, why in LOCKED:
        for k in keys.split():
            if key == k or key.startswith(k + "."):
                return why
    return None


# ---- models: role -> field, for the models.local.yaml side
def model_key(role, field="model"):
    return "models.roles.%s.%s" % (role, field)


MODEL_KEYS = {}
for _r in ROLES:
    MODEL_KEYS[model_key(_r)] = {"type": "enum", "role": _r, "field": "model",
                                 "choices": KNOWN_MODELS}
MODEL_KEYS[model_key("orchestrator", "effort")] = {"type": "enum", "role": "orchestrator", "field": "effort", "choices": EFFORTS}

KEY_PART = re.compile(r"^[A-Za-z0-9_]+$")


# ---------------------------------------------------------------- small helpers

def clean_env():
    """The environment for git and yq: nothing a hook or a parent run left about another repository."""
    return {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}


def run(cmd, timeout=15, env=None, cwd=None):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env or clean_env(), cwd=cwd,
                              stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired):
        return None


def sha(path):
    """A version of a file for the stale check: its content hash, or 'absent'."""
    try:
        with open(path, "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()
    except OSError:
        return "absent"


def yq_json(path):
    """A YAML file as JSON-able data: ({}, None) when it is absent or empty, (None, problem) when it cannot be read."""
    if not os.path.isfile(path):
        return {}, None
    r = run(["yq", "-o=json", ".", path])
    if r is None or r.returncode != 0:
        return None, "yq could not parse %s" % os.path.basename(path)
    try:
        v = json.loads(r.stdout or "null")
    except ValueError:
        return None, "yq printed invalid JSON"
    return ({} if v is None else v), (None if v is None or isinstance(v, dict) else "the top level must be a mapping")


def dig(d, dotted, default=None):
    for k in dotted.split("."):
        if not isinstance(d, dict) or d.get(k) is None:
            return default
        d = d[k]
    return d


def tracking(config_path, branch):
    """How a factory.yaml is saved: {mode, reason, top, rel}. mode is 'local' (not in git: written in place), 'pr' (on
    origin/<branch>, which the gate reads: a pull request) or 'readonly' (tracked in git but not on origin: reason says why)."""
    out = {"mode": "local", "reason": None, "top": None, "rel": None}
    d = os.path.dirname(os.path.realpath(config_path))
    r = run(["git", "-C", d, "rev-parse", "--show-toplevel"])
    if r is None or r.returncode != 0:
        return out
    top = r.stdout.strip()
    rel = os.path.relpath(os.path.realpath(config_path), os.path.realpath(top))
    out.update(top=top, rel=rel)
    on_origin = run(["git", "-C", top, "cat-file", "-e", "origin/%s:%s" % (branch, rel)])
    if on_origin is not None and on_origin.returncode == 0:
        out["mode"] = "pr"
        return out
    tracked = run(["git", "-C", top, "ls-files", "--error-unmatch", "--", rel])
    if tracked is not None and tracked.returncode == 0:
        out.update(mode="readonly", reason="%s is tracked in git but is not on origin/%s, so a pull request cannot change what the gate reads. "
                   "Change it in git." % (os.path.basename(config_path), branch))
    return out


def origin_blob(top, branch, rel):
    """The bytes of the file on origin/<branch> as the checkout last fetched it, or None."""
    try:
        r = subprocess.run(["git", "-C", top, "show", "origin/%s:%s" % (branch, rel)], capture_output=True, timeout=15,
                           env=clean_env(), stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return r.stdout if r.returncode == 0 else None


def git(args, cwd, timeout=NET_SECONDS):
    """(True, output) or (False, why) for one git or gh command. Never asks for a password."""
    env = dict(clean_env(), GIT_TERMINAL_PROMPT="0", GH_PROMPT_DISABLED="1")
    r = run(args, timeout=timeout, env=env, cwd=cwd)
    if r is None:
        return False, "%s did not finish (not found or too slow)" % args[0]
    if r.returncode != 0:
        return False, (r.stderr.strip() or r.stdout.strip() or "%s failed" % " ".join(args[:2]))[:600]
    return True, r.stdout.strip()


def open_dashboard_pr(top):
    """(url or None, problem or None): an open pull request whose branch the dashboard made."""
    ok, out = git(["gh", "pr", "list", "--state", "open", "--limit", "100", "--json", "number,url,headRefName"], top, 30)
    if not ok:
        return None, "Could not check for an open pull request (gh): %s" % out
    try:
        for pr in json.loads(out or "[]"):
            if str(pr.get("headRefName", "")).startswith(PR_BRANCH_PREFIX):
                return pr.get("url") or "(open pull request %s)" % pr.get("number"), None
    except (ValueError, AttributeError):
        return None, "Could not read the list of pull requests from gh."
    return None, None


def inside(root, path):
    """True when path (which need not exist) stays inside root once symlinks are followed: the nearest existing parent is
    resolved, so a link that leaves the folder is caught whether or not the file exists."""
    root = os.path.realpath(root)
    path = os.path.abspath(path)
    rest = []
    while not os.path.lexists(path):
        path, tail = os.path.split(path)
        rest.append(tail)
        if not tail:
            return False
    full = os.path.join(os.path.realpath(path), *reversed(rest))
    return full == root or full.startswith(root.rstrip("/") + "/")


def path_problem(scope, value, repo):
    """Why a path value is not allowed, or None. repo: relative to the repository, never above it. home: inside ~."""
    if not isinstance(value, str) or not value.strip() or "\x00" in value or "\n" in value:
        return "must be a path"
    if scope == "repo":
        if value.startswith(("/", "~")) or ".." in value.split("/"):
            return "must be a path inside the repository (no leading / or ~, no ..)"
        if not repo or not os.path.isdir(repo):
            return "the repository folder is not there, so the path cannot be checked"
        return None if inside(repo, os.path.join(repo, value)) else "must stay inside the repository"
    home = os.path.expanduser("~")
    full = os.path.expanduser(value)
    if not os.path.isabs(full) or ".." in full.split("/"):
        return "must be a path inside your home folder (~/... or absolute, no ..)"
    return None if inside(home, full) else "must stay inside your home folder"


# ---------------------------------------------------------------- one value

def regex_problem(v):
    """None when the gate's `grep -Eiq` accepts the pattern and it cannot match an empty line, else why not."""
    try:
        r = subprocess.run(["grep", "-Eiq", "-e", v], input=b"", capture_output=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return None  # no grep to ask: the gate's loader still checks it
    if r.returncode == 2:
        return "must be a valid extended regular expression"
    if r.returncode == 0:
        return "must not match an empty line (a branch such as a| would match every run)"
    return None


def check_value(spec, v, repo):
    """(normalised value, None) or (None, why not)."""
    t = spec["type"]
    if t == "bool":
        return (v, None) if isinstance(v, bool) else (None, "must be on or off")
    if t == "int":
        if isinstance(v, bool) or not isinstance(v, int):
            return None, "must be a whole number"
        lo = spec.get("min", 0)
        return (v, None) if v >= lo else (None, "must be %d or more" % lo)
    if t in ("str", "name", "enum"):
        if not isinstance(v, str) or "\x00" in v or "\n" in v or len(v) > MAX_TEXT:
            return None, "must be one line of text"
        if not v.strip() and not spec.get("empty"):
            return None, "must not be empty"
        if spec.get("regex") and v.strip():
            why = regex_problem(v)
            if why:
                return None, why
        if t == "name" and (v in (".", "..") or "/" in v):
            return None, "must be a plain file or folder name"
        if t == "enum" and v not in spec["choices"]:
            return None, "must be one of %s" % ", ".join(spec["choices"])
        return v, None
    if t == "path":
        why = path_problem(spec["scope"], v, repo)
        return (v, None) if not why else (None, why)
    if t in ("list", "paths", "sizes"):
        if not isinstance(v, list) or len(v) > MAX_LIST:
            return None, "must be a list"
        for x in v:
            if not isinstance(x, str) or not x.strip() or "\x00" in x or "\n" in x or len(x) > MAX_TEXT:
                return None, "each item must be one line of text"
            if t == "sizes" and x not in SIZES:
                return None, "each item must be S, M or L"
            if t == "paths" and path_problem(spec["scope"], x, repo):
                return None, "%s: %s" % (x, path_problem(spec["scope"], x, repo))
        if len(set(v)) != len(v):
            return None, "must not repeat an item"
        return v, None
    if t == "sizemap":
        if not isinstance(v, dict) or set(v) - set(SIZES):
            return None, "must give minutes for S, M and L"
        for k, x in v.items():
            if isinstance(x, bool) or not isinstance(x, int) or x < spec.get("min", 0):
                return None, "%s must be a whole number, %d or more" % (k, spec.get("min", 0))
        return v, None
    return None, "unknown field type"


# ---------------------------------------------------------------- browsing (names only, never contents)

def browse(root, rel):
    """The entries of a folder inside root: {"path", "entries": [{"name", "dir"}]}, or {"error"}. A link that leaves the
    root is not listed and a folder outside it is refused. The contents of a file are never read."""
    if not root or not os.path.isdir(root):
        return {"error": "that folder is not there"}
    rel = rel or ""
    if not isinstance(rel, str) or "\x00" in rel or rel.startswith(("/", "~")) or ".." in rel.split("/"):
        return {"error": "not a folder inside the allowed folder"}
    base = os.path.join(root, rel)
    if not inside(root, base) or not os.path.isdir(base):
        return {"error": "not a folder inside the allowed folder"}
    real_root = os.path.realpath(root)
    out = []
    try:
        names = sorted(os.listdir(base), key=str.lower)
    except OSError:
        return {"error": "could not read that folder"}
    for n in names:
        if n == ".git":
            continue
        full = os.path.join(base, n)
        real = os.path.realpath(full)
        if not (real == real_root or real.startswith(real_root.rstrip("/") + "/")):
            continue
        out.append({"name": n, "dir": os.path.isdir(real)})
        if len(out) >= BROWSE_LIMIT:
            break
    return {"path": os.path.normpath(rel) if rel else "", "entries": out}


# ---------------------------------------------------------------- models

def models_default(setup, engine_dir, branch):
    """(factory-models.yaml as data, problem). The project's copy on origin/<branch>, else the engine's file."""
    texts = []
    if setup.repo and os.path.isdir(setup.repo):
        r = run(["git", "-C", setup.repo, "show", "origin/%s:factory-models.yaml" % branch])
        if r is not None and r.returncode == 0 and r.stdout.strip():
            texts.append(r.stdout)
    if not texts and engine_dir:
        try:
            with open(os.path.join(engine_dir, "factory-models.yaml"), encoding="utf-8") as f:
                texts.append(f.read())
        except OSError:
            pass
    if not texts:
        return None, "factory-models.yaml could not be read, so models cannot be edited here"
    fd, tmp = tempfile.mkstemp(prefix="models-default.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(texts[0])
        data, why = yq_json(tmp)
    finally:
        os.unlink(tmp)
    return (data if isinstance(data, dict) else None), why


def merged_models(default, local):
    out = {"profiles": dict(default.get("profiles") or {}), "roles": {}, "by_size": {}}
    for src in (default, local):
        for r, e in (src.get("roles") or {}).items():
            out["roles"][r] = dict(out["roles"].get(r) or {}, **(e if isinstance(e, dict) else {}))
        for z, roles in (src.get("by_size") or {}).items():
            for r, e in (roles or {}).items():
                cur = out["by_size"].setdefault(str(z), {})
                cur[r] = dict(cur.get(r) or {}, **(e if isinstance(e, dict) else {}))
        for p, e in (src.get("profiles") or {}).items():
            out["profiles"][p] = e
    return out


def family(model):
    for f in FAMILIES:
        if re.search(r"(^|[-_./])%s([-_./]|$)" % f, model or ""):
            return f
    return None


def models_problems(cfg):
    """The gate's checks (scripts/watcher-gate.sh) on a merged models config, for what an edit can break."""
    bad = []
    for r, e in cfg["roles"].items():
        if r not in ROLES:
            bad.append("unknown role %s" % r)
            continue
        if not isinstance(e, dict):
            bad.append("role %s is not a mapping" % r)
            continue
        extra = set(e) - {"model", "effort", "profile"}
        if extra:
            bad.append("role %s: unknown key %s" % (r, sorted(extra)[0]))
        if not isinstance(e.get("model"), str) or not e["model"].strip():
            bad.append("role %s: model is empty" % r)
        if e.get("effort") is not None and str(e["effort"]) not in EFFORTS:
            bad.append("role %s: effort %r is not one of %s" % (r, e["effort"], "/".join(EFFORTS)))
        if r in SUBAGENTS and isinstance(e.get("model"), str) and not family(e["model"]):
            bad.append("role %s: %s is not an opus, sonnet or haiku model; subagents can only use those" % (r, e["model"]))
        if e.get("profile") is not None and e["profile"] not in cfg["profiles"]:
            bad.append("role %s: unknown profile %r" % (r, e["profile"]))
    for r in ROLES:
        if r not in cfg["roles"]:
            bad.append("role %s is missing" % r)
    sets = {"default": cfg["roles"]}
    for z, roles in cfg["by_size"].items():
        if z not in SIZES:
            bad.append("by_size key %s is not S, M or L" % z)
            continue
        sets["size " + z] = {r: dict(cfg["roles"].get(r) or {}, **(roles.get(r) or {})) for r in ROLES}
    for where, roles in sets.items():  # one run maps one model per family, or no run starts
        seen = {}
        for r in SUBAGENTS:
            m = (roles.get(r) or {}).get("model")
            f = family(m) if isinstance(m, str) else None
            if f and seen.setdefault(f, (m, r))[0] != m:
                bad.append("%s: %s wants %s but %s already maps %s to %s; one run can use one model per family"
                           % (where, r, m, seen[f][1], f, seen[f][0]))
                break
    return bad


# ---------------------------------------------------------------- the editor

class Editor:
    """What the page may change. Holds the unlock time and the one-at-a-time lock; everything else is read from the files."""

    def __init__(self, here, default_fn, log):
        """here: the folder this module's dashboard runs from (factory-config.sh may be next to it). default_fn(setup, key):
        a key's default. log(text): where a change is logged."""
        self.here, self.default_fn, self.log = here, default_fn, log
        self.lock = threading.Lock()            # one save at a time
        self.prompt_lock = threading.Lock()     # one confirmation at a time
        self.unlocked_until = 0.0

    # -- the confirmation (a macOS password or Touch ID prompt, raised here, not by the page)
    @staticmethod
    def confirm(reason):
        """(True, '') when the owner confirmed; (False, why) when the prompt was cancelled, failed or is unavailable.
        FACTORY_DASHBOARD_AUTH names a stand-in command for tests: it gets the reason and exits 0 to confirm."""
        stub = os.environ.get("FACTORY_DASHBOARD_AUTH")
        if stub:
            cmd = [stub, reason]
        else:
            cmd = ["/usr/bin/osascript", "-e",
                   'on run argv\ndo shell script "/usr/bin/true" with prompt (item 1 of argv) with administrator privileges\nend run',
                   reason]
        try:
            r = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=CONFIRM_SECONDS)
        except subprocess.TimeoutExpired:
            return False, "the confirmation timed out"
        except OSError:
            return False, "the macOS confirmation prompt is not available"
        return (True, "") if r.returncode == 0 else (False, "the confirmation was cancelled or failed")

    def unlocked(self):
        return time.time() < self.unlocked_until

    # -- one project, as the page needs it
    def context(self, setup, engine_dir, global_dir):
        branch = dig(setup.cfg, "project.default_branch", "main")
        track = tracking(setup.config_path, branch) if os.path.isfile(setup.config_path) else {"mode": "local", "reason": None, "top": None, "rel": None}
        reason = track["reason"]
        factory_ro = reason or (None if os.path.isfile(setup.config_path) and not setup.problem else
                                "There is no readable factory.yaml to edit (%s)." % (setup.problem or "missing"))
        default, mproblem = models_default(setup, engine_dir, branch)
        local, lproblem = yq_json(os.path.join(setup.state_dir, "models.local.yaml"))
        models_ro = mproblem or (("models.local.yaml cannot be read: %s" % lproblem) if lproblem else None)
        if not models_ro and not os.path.isdir(setup.state_dir):
            models_ro = "The state folder %s is not there." % setup.state_dir
        blob = origin_blob(track["top"], branch, track["rel"]) if track["mode"] == "pr" else None
        factory_version = hashlib.sha256(blob).hexdigest() if blob is not None else sha(setup.config_path)
        if track["mode"] == "pr" and blob is None:
            factory_ro = "origin/%s:%s could not be read from the project's checkout." % (branch, track["rel"])
        return {"setup": setup, "branch": branch, "engine": engine_dir, "global_dir": global_dir, "factory_ro": factory_ro, "models_ro": models_ro,
                "default": default or {}, "local": local or {}, "repo": self.repo_of(setup),
                "factory_version": factory_version, "mode": track["mode"], "top": track["top"], "rel": track["rel"], "models_version": sha(os.path.join(setup.state_dir, "models.local.yaml"))}

    @staticmethod
    def repo_of(setup):
        return setup.repo or os.path.expanduser(dig(setup.cfg, "project.repo_path", "") or "")

    def summary(self, ctx):
        """The per-project block of /api/config: versions and read-only reasons, plus the models' values."""
        merged = merged_models(ctx["default"], ctx["local"]) if ctx["default"] else None
        return {"factory": {"editable": not ctx["factory_ro"], "reason": ctx["factory_ro"], "version": ctx["factory_version"],
                            "mode": ctx["mode"], "branch": ctx["branch"]},
                "models": {"editable": not ctx["models_ro"], "reason": ctx["models_ro"], "version": ctx["models_version"],
                           "effective": (merged or {}).get("roles") or {}},
                "unlocked": self.unlocked(), "unlocked_seconds": max(0, int(self.unlocked_until - time.time())),
                "model_choices": KNOWN_MODELS, "efforts": EFFORTS, "reinstall_command": REINSTALL_COMMAND}

    def describe(self, ctx, key, shown_value):
        """The edit descriptor of one option row (the page draws the field from it)."""
        why = locked_reason(key)
        if why:
            return {"mode": "locked", "reason": why}
        if key in MODEL_KEYS:
            return self.describe_model(ctx, key)
        spec = EDITABLE.get(key)
        if not spec:
            return {"mode": "readonly", "reason": "Not editable here."}
        if ctx["factory_ro"]:
            return {"mode": "readonly", "reason": ctx["factory_ro"]}
        s = ctx["setup"]
        cur = dig(s.disk_cfg, key)
        out = {"mode": "edit", "file": "factory", "key": key, "current": shown_value if cur is None else cur,
               "pr": ctx["mode"] == "pr"}
        out.update({k: v for k, v in spec.items()})
        if spec["type"] in ("path", "paths"):
            out["browsable"] = bool(ctx["repo"]) if spec["scope"] == "repo" else True
        return out

    def describe_model(self, ctx, key):
        spec = MODEL_KEYS[key]
        if ctx["models_ro"]:
            return {"mode": "readonly", "reason": ctx["models_ro"]}
        role, field = spec["role"], spec["field"]
        merged = merged_models(ctx["default"], ctx["local"])
        default = (ctx["default"].get("roles") or {}).get(role, {}).get(field)
        local = ((ctx["local"].get("roles") or {}).get(role) or {}).get(field)
        out = {"mode": "edit", "file": "models", "key": key, "type": "enum", "choices": list(spec["choices"]),
               "current": (merged["roles"].get(role) or {}).get(field), "default": default, "override": local is not None,
               "role": role, "field": field, "resettable": True}
        if out["current"] and out["current"] not in out["choices"]:
            out["choices"] = out["choices"] + [out["current"]]
        return out

    # -- picker
    def list_folder(self, ctx, scope, rel):
        if scope == "repo":
            root = ctx["repo"]
        elif scope == "home":
            root = os.path.expanduser("~")
        else:
            return {"error": "unknown folder"}
        return browse(root, rel)

    # -- preview and save
    def apply(self, ctx, msg, save):
        """Check a change and, when save is true and everything passes, write it. Returns a dict for the page:
        ok, problems, changes [{key, old, new}], reinstall [{key, command}], and on a save the new version."""
        problems = []
        res = {"ok": False, "problems": problems, "changes": [], "reinstall": []}
        which, base, changes = msg.get("file"), msg.get("base"), msg.get("changes")
        if which not in ("factory", "models"):
            problems.append("unknown file")
            return res
        if not isinstance(changes, dict) or not changes or len(changes) > MAX_CHANGES:
            problems.append("no changes to save")
            return res
        if not isinstance(base, str):
            problems.append("the page did not say which version of the file it read")
            return res
        ro = ctx["factory_ro"] if which == "factory" else ctx["models_ro"]
        if ro:
            problems.append("read-only: %s" % ro)
            return res
        table = {k: s for k, s in EDITABLE.items()} if which == "factory" else MODEL_KEYS
        clean = {}
        for key, value in changes.items():
            if not isinstance(key, str) or not all(KEY_PART.match(p) for p in key.split(".")):
                problems.append("%r: not a config key" % str(key)[:80])
                continue
            why = locked_reason(key)
            if why:
                problems.append("%s: locked. %s" % (key, why))
                continue
            spec = table.get(key)
            if not spec:
                problems.append("%s: not a key the page can change" % key)
                continue
            if which == "models" and value is None:
                clean[key] = None  # reset to default
                continue
            v, bad = check_value(spec, value, ctx["repo"])
            if bad:
                problems.append("%s: %s" % (key, bad))
            else:
                clean[key] = v
        if problems:
            return res
        with self.lock:
            try:
                if which == "factory" and ctx["mode"] == "pr":
                    return self.write_pr(ctx, base, clean, save, res)
                return self.write(ctx, which, base, clean, save, res)
            except OSError as e:
                problems.append("Not saved: %s" % (e.strerror or e))
                res["ok"] = False
                return res

    def write_pr(self, ctx, base, clean, save, res):
        """A factory.yaml on origin/<branch>: edit a copy of that file in a scratch folder and, on a save, publish it as a pull
        request. A preview reads the local origin ref only (no fetch); a save fetches first."""
        problems, top, branch, rel = res["problems"], ctx["top"], ctx["branch"], ctx["rel"]
        url, bad = open_dashboard_pr(top)
        if bad or url:
            problems.append(bad or "A pull request from the dashboard is already open: %s. Merge or close it, then change the file again." % url)
            if url:
                res["pull_request"] = {"url": url, "existing": True}
            return res
        scratch = tempfile.mkdtemp(prefix="bf-dashboard-")
        try:
            if save:
                ok, out = git(["git", "fetch", "--no-tags", "origin", "+refs/heads/%s:refs/remotes/origin/%s" % (branch, branch)], top)
                if not ok:
                    problems.append("Could not fetch origin/%s: %s" % (branch, out))
                    return res
            blob = origin_blob(top, branch, rel)
            if blob is None:
                problems.append("origin/%s:%s could not be read from the project's checkout." % (branch, rel))
                return res
            target = os.path.join(scratch, os.path.basename(rel))
            with open(target, "wb") as f:
                f.write(blob)
            return self.write(ctx, "factory", base, clean, save, res, target=target)
        finally:
            shutil.rmtree(scratch, ignore_errors=True)

    def write(self, ctx, which, base, clean, save, res, target=None):
        """target is set only for a pull request: the scratch copy of the file on origin/<branch>."""
        problems, setup = res["problems"], ctx["setup"]
        pr = target is not None
        if not pr:
            target = setup.config_path if which == "factory" else os.path.join(setup.state_dir, "models.local.yaml")
        if sha(target) != base:
            problems.append("The file changed since the page read it. Reload the page and make the change again.")
            return res
        old_data, why = yq_json(target)
        if old_data is None:
            problems.append(why)
            return res
        directory = os.path.dirname(os.path.realpath(target)) or "."
        fd, cand = tempfile.mkstemp(prefix=".%s." % os.path.basename(target), suffix=".new", dir=directory)
        os.close(fd)
        try:
            if os.path.isfile(target):
                with open(target, "rb") as src, open(cand, "wb") as dst:
                    dst.write(src.read())
                    dst.flush()
                    os.fsync(dst.fileno())
            changes = []
            for key, new in clean.items():
                if which == "factory":
                    old = dig(old_data, key)
                    if old is None:
                        old = self.default_fn(setup, key)
                    if old == new:
                        continue
                    if not self.yq_set(cand, key.split("."), new, problems):
                        return res
                else:
                    spec = MODEL_KEYS[key]
                    path = ["roles", spec["role"], spec["field"]]
                    default = (ctx["default"].get("roles") or {}).get(spec["role"], {}).get(spec["field"])
                    local = dig(old_data, ".".join(path))
                    old = local if local is not None else default
                    want = default if new is None else new
                    if want == default:  # only keys that differ from the default are kept
                        if local is None:
                            continue
                        if not self.yq_unset(cand, path, problems):
                            return res
                    else:
                        if local == want:
                            continue
                        if not self.yq_set(cand, path, want, problems):
                            return res
                    new = want
                changes.append({"key": key, "old": old, "new": new})
            if not changes:
                problems.append("Nothing changed: every value is already what you chose.")
                return res
            res["changes"] = changes
            res["reinstall"] = [{"key": c["key"], "command": REINSTALL_COMMAND} for c in changes if c["key"] in REINSTALL]
            new_data, why = yq_json(cand)
            if new_data is None:
                problems.append(why)
                return res
            problems += self.validate(ctx, which, cand, new_data)
            if problems:
                return res
            res["ok"] = True
            auto = [c["key"] for c in changes if c["key"].startswith("automation.")]
            res["confirm"] = {"automation": auto, "unlocked": self.unlocked()}
            if not save:
                return res
            res["ok"] = False
            bad = self.confirm_changes(setup, auto)
            if bad:
                problems.append(bad)
                return res
            if pr:
                if not self.publish(ctx, cand, base, changes, res):
                    return res
            else:
                self.commit(setup, target, cand, new_data, which)
                cand = None
            for c in changes:
                self.log("config change: %s %s %s: %s -> %s" % (setup.slug, which, c["key"], json.dumps(c["old"], ensure_ascii=False), json.dumps(c["new"], ensure_ascii=False)))
            self.record(setup, which, changes)
            res["ok"] = True
            if not pr:
                res["version"] = sha(target)
            return res
        finally:
            if cand and os.path.exists(cand):
                os.unlink(cand)

    def publish(self, ctx, cand, base, changes, res):
        """Commit the new factory.yaml in a temporary worktree of the fetched origin/<branch>, push it to a new branch and open
        a pull request. True when the pull request is open; else a reason is in res["problems"]. The worktree is always removed."""
        problems, top, branch, rel = res["problems"], ctx["top"], ctx["branch"], ctx["rel"]
        name = PR_BRANCH_PREFIX + datetime.now().strftime("%Y%m%d-%H%M%S")
        holder = tempfile.mkdtemp(prefix="bf-dashboard-wt-")
        wt = os.path.join(holder, "wt")
        added = False
        try:
            ok, out = git(["git", "worktree", "add", "--detach", wt, "origin/%s" % branch], top, 60)
            if not ok:
                problems.append("Could not make a temporary worktree: %s" % out)
                return False
            added = True
            if sha(os.path.join(wt, rel)) != base:
                problems.append("The file changed on origin/%s since the page read it. Reload the page and make the change again." % branch)
                return False
            shutil.copyfile(cand, os.path.join(wt, rel))
            ok, out = git(["git", "add", "--", rel], wt, 30)
            staged = git(["git", "diff", "--cached", "--name-only"], wt, 30) if ok else (False, out)
            if not staged[0] or staged[1].splitlines() != [rel]:
                problems.append("Not saved: the commit would not change only %s (%s)." % (rel, staged[1] or "nothing staged"))
                return False
            who = []
            have = run(["git", "config", "user.email"], cwd=wt)
            if not (have and have.stdout.strip()):
                who = ["-c", "user.name=Bullet Farm dashboard", "-c", "user.email=dashboard@bullet-farm.invalid"]
            lines = ["- %s: %s -> %s" % (c["key"], json.dumps(c["old"], ensure_ascii=False), json.dumps(c["new"], ensure_ascii=False)) for c in changes]
            title = "Change %s from the dashboard" % os.path.basename(rel)
            ok, out = git(["git", "-c", "core.hooksPath=/dev/null"] + who + ["commit", "-q", "--no-verify", "-m", title + "\n\n" + "\n".join(lines)], wt, 30)
            if not ok:
                problems.append("Could not commit: %s" % out)
                return False
            ok, out = git(["git", "-c", "core.hooksPath=/dev/null", "push", "--no-verify", "origin", "HEAD:refs/heads/%s" % name], wt)
            if not ok:
                problems.append("Could not push the branch %s: %s" % (name, out))
                return False
            body = ("Opened from the Bullet Farm dashboard. It changes only `%s`:\n\n%s\n\nThe gate reads this file from `origin/%s`, "
                    "so the change applies after you merge this pull request." % (rel, "\n".join(lines), branch))
            ok, out = git(["gh", "pr", "create", "--base", branch, "--head", name, "--title", title, "--body", body], wt)
            if not ok:
                problems.append("The branch %s was pushed but the pull request could not be opened (gh): %s" % (name, out))
                git(["git", "push", "--no-verify", "origin", "--delete", name], wt)  # our own new branch: take it back
                return False
            urls = [x for x in out.splitlines() if x.startswith("http")]
            res["pull_request"] = {"url": urls[-1] if urls else out, "branch": name, "existing": False}
            return True
        finally:
            if added:
                git(["git", "worktree", "remove", "--force", wt], top, 60)
            shutil.rmtree(holder, ignore_errors=True)
            git(["git", "worktree", "prune"], top, 30)

    def confirm_changes(self, setup, auto):
        """None when the owner confirmed what is needed, else why nothing is written. Each automation.* change has its own
        prompt; the first confirmation of any kind unlocks the other keys for UNLOCK_SECONDS."""
        needed = [("Bullet Farm (%s): change %s" % (setup.slug, k)) for k in auto]
        if not needed and not self.unlocked():
            needed = ["Bullet Farm (%s): unlock editing the config for %d minutes" % (setup.slug, UNLOCK_SECONDS // 60)]
        for reason in needed:
            if not self.prompt_lock.acquire(blocking=False):
                return "A confirmation is already waiting on this Mac."
            try:
                ok, why = self.confirm(reason)
            finally:
                self.prompt_lock.release()
            if not ok:
                return "Not saved: %s." % why
            self.unlocked_until = time.time() + UNLOCK_SECONDS
        return None

    # -- the files
    @staticmethod
    def yq_set(path, parts, value, problems):
        env = dict(clean_env(), BF_VALUE=json.dumps(value, ensure_ascii=False))
        dotted = ".%s" % ".".join(parts)
        r = run(["yq", "-i", '%s = env(BF_VALUE) | %s style=""' % (dotted, dotted), path], env=env)
        if r is None or r.returncode != 0:
            problems.append("could not edit %s" % ".".join(parts))
            return False
        return True

    @staticmethod
    def yq_unset(path, parts, problems):
        dotted = ".%s" % ".".join(parts)
        expr = "del(%s)" % dotted
        for n in range(len(parts) - 1, 0, -1):  # an emptied map goes too: nothing is left behind that sets nothing
            expr += " | del(.%s | select(length == 0))" % ".".join(parts[:n])
        r = run(["yq", "-i", expr, path])
        if r is None or r.returncode != 0:
            problems.append("could not reset %s" % ".".join(parts))
            return False
        return True

    def validate(self, ctx, which, cand, data):
        """Problems with the whole new file, empty when it is good: the gate's loader for factory.yaml, the gate's models
        checks for models.local.yaml."""
        if which == "models":
            cfg = merged_models(ctx["default"], data)
            return models_problems(cfg)
        loader = next((p for p in (os.environ.get("FACTORY_DASHBOARD_LOADER"), os.path.join(self.here, "factory-config.sh"),
                                   os.path.join(self.here, "..", "factory-config.sh"), os.path.join(ctx["global_dir"], "factory-config.sh"),
                                   os.path.join(ctx["engine"] or "", "scripts", "factory-config.sh")) if p and os.path.isfile(p)), None)
        if not loader:
            return ["The gate's config loader (factory-config.sh) was not found, so the file cannot be checked: nothing was written."]
        r = run(["/bin/bash", "-c", '. "$1"; _factory_config_check "$2"', "_", loader, cand], timeout=30)
        if r is None or r.returncode != 0:
            return ["The gate's config loader could not be run: nothing was written."]
        lines = r.stdout.splitlines()
        if lines[:1] == ["ok"]:
            return []
        return [x for x in lines[1:] if x.strip()][:20] or ["The gate's loader rejected the new file."]

    def commit(self, setup, target, cand, new_data, which):
        """Backup, then swap in. A models file with nothing left in it is removed (the gate rejects an empty one)."""
        if os.path.isfile(target):
            try:
                os.chmod(cand, os.stat(target).st_mode & 0o777)
            except OSError:
                pass
        else:
            os.chmod(cand, 0o644)
        if os.path.isfile(target) and os.path.isdir(setup.state_dir):
            bdir = os.path.join(setup.state_dir, "config-backups")
            os.makedirs(bdir, exist_ok=True)
            stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
            bak = os.path.join(bdir, "%s.%s.bak" % (os.path.basename(target), stamp))
            n = 1
            while os.path.exists(bak):
                n += 1
                bak = os.path.join(bdir, "%s.%s-%d.bak" % (os.path.basename(target), stamp, n))
            with open(target, "rb") as s, open(bak, "wb") as d:
                d.write(s.read())
                d.flush()
                os.fsync(d.fileno())
            old = sorted(f for f in os.listdir(bdir) if f.startswith(os.path.basename(target) + "."))
            for f in old[:-BACKUPS_KEPT]:
                try:
                    os.unlink(os.path.join(bdir, f))
                except OSError:
                    pass
        if which == "models" and not new_data:
            os.unlink(target)
            return
        with open(cand, "rb+") as f:
            os.fsync(f.fileno())
        os.replace(cand, os.path.realpath(target))  # a symlinked file stays a link; the real file is replaced

    @staticmethod
    def record(setup, which, changes):
        """One line per change in <state dir>/config-changes.log."""
        try:
            with open(os.path.join(setup.state_dir, "config-changes.log"), "a", encoding="utf-8") as f:
                for c in changes:
                    f.write(json.dumps({"at": datetime.now().astimezone().isoformat(timespec="seconds"), "project": setup.slug,
                                        "file": which, "key": c["key"], "old": c["old"], "new": c["new"]}, ensure_ascii=False) + "\n")
        except OSError:
            pass
