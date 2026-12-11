"""Guided setup for the dashboard (BUL-75). Used by scripts/factory-dashboard.py; no web code and no server code here.

What the setup page can ask for, and what each does:
  * prerequisites: which tools are on this Mac, with the command that fixes a missing one. Read only.
  * browse: the sub-folders of a folder inside the home folder, to pick a project. Names only, never file contents.
  * detect: `factory-detect.sh` for a folder (name, slug, GitHub repo, branch, commands, Linear teams), the state of the
    two Linear Keychain items (found or not; their values are never read), and the commands to add a missing key.
  * preview: the config `factory init --print-config` would write, and the files init would add to the project.
  * the init command line for a run (values checked first); the server runs it after the owner's confirmation.
Nothing here writes a file. A value is checked against a fixed pattern before it reaches a command line, and a command line is
always a list (no shell). Secrets are never typed into the page: a missing key comes with the command to run in a terminal.
"""
import json
import os
import platform
import re
import shutil
import subprocess

TOOL_SECONDS = 15
BROWSE_LIMIT = 500
MAX_CONFIG_TEXT = 20000
HOOKS = ("block-main-push.sh", "block-main-push.py", "post-edit-format.sh", "stop-run-tests.sh")

NAME_RE = re.compile(r"^[^\x00-\x1f\x7f-][^\x00-\x1f\x7f]{0,79}$")
SLUG_RE = re.compile(r"^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$")
GITHUB_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9._-]+$")
TEAM_RE = re.compile(r"^[A-Za-z][A-Za-z0-9]{0,9}$")
BRANCH_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]{0,59}$")
COMMAND_RE = re.compile(r"^[^\x00-\x1f\x7f-][^\x00-\x1f\x7f]{0,299}$")
# field -> (the init flag, whether it may be empty, the pattern, what to say)
FIELDS = {
    "name": ("--name", False, NAME_RE, "a name of up to 80 characters"),
    "slug": ("--slug", False, SLUG_RE, "lower case letters, digits and dashes"),
    "github": ("--github", False, GITHUB_RE, "owner/name"),
    "team_key": ("--team-key", False, TEAM_RE, "the letters and digits before the dash in your issue numbers"),
    "branch_prefix": ("--branch-prefix", False, BRANCH_RE, "letters, digits, . _ - and /"),
    "owner": ("--owner", False, NAME_RE, "your full name, as in Linear"),
    "default_branch": ("--default-branch", True, BRANCH_RE, "a branch name"),
    "install": ("--install-cmd", True, COMMAND_RE, "one line of up to 300 characters"),
    "test": ("--test-cmd", True, COMMAND_RE, "one line of up to 300 characters"),
    "lint": ("--lint-cmd", True, COMMAND_RE, "one line of up to 300 characters"),
}


def tool_env():
    """PATH with the places Homebrew and uv install to: the launchd job's PATH may not have them."""
    extra = [os.path.expanduser("~/.local/bin"), "/opt/homebrew/bin", "/usr/local/bin"]
    cur = os.environ.get("PATH", "").split(os.pathsep)
    return dict(os.environ, PATH=os.pathsep.join(cur + [p for p in extra if p not in cur]))


def run(cmd, cwd=None, timeout=TOOL_SECONDS, env=None):
    """(exit code, stdout, stderr); (None, '', why) when it could not run."""
    try:
        r = subprocess.run(cmd, cwd=cwd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout, env=env or tool_env())
    except subprocess.TimeoutExpired:
        return None, "", "timed out"
    except OSError as e:
        return None, "", e.strerror or str(e)
    return r.returncode, r.stdout, r.stderr


def is_release(engine):
    return os.path.isfile(os.path.join(engine, "RELEASE"))


# ---------------------------------------------------------------- prerequisites

def prerequisites(engine):
    """[{name, ok, detail, fix, optional}]: each tool the engine needs, with the command that installs a missing one."""
    env = tool_env()
    which = lambda n: shutil.which(n, path=env["PATH"])
    out = []

    def add(name, ok, detail, fix="", optional=False):
        out.append({"name": name, "ok": bool(ok), "detail": detail, "fix": "" if ok else fix, "optional": optional})

    add("macOS", platform.system() == "Darwin", platform.system() or "unknown", "Bullet Farm needs macOS (launchd and the Keychain).")
    for tool, fix in (("git", "xcode-select --install"), ("jq", "brew install jq"), ("uv", "brew install uv")):
        add(tool, which(tool), which(tool) or "not found", fix)
    yq = which("yq")
    code, so, _ = run([yq, "--version"], env=env) if yq else (None, "", "")
    add("yq (mikefarah, v4)", yq and code == 0 and "mikefarah" in so and " v4" in so, (so.strip() if yq else "not found"), "brew install yq")
    gh = which("gh")
    code = run([gh, "auth", "status"], env=env)[0] if gh else None
    add("gh, signed in", gh and code == 0, ("signed in" if code == 0 else "not signed in") if gh else "not found",
        "brew install gh" if not gh else "gh auth login")
    claude = os.path.expanduser("~/.local/bin/claude")
    claude = claude if os.access(claude, os.X_OK) else which("claude")
    add("claude (Claude Code)", claude, claude or "not found", "curl -fsSL https://claude.ai/install.sh | bash   (then: claude auth login)")
    if not is_release(engine):
        add("Node 24 (to build this page)", True, "only needed to rebuild the page from a clone; this one is already built", optional=True)
    return out


# ---------------------------------------------------------------- folders

def home():
    return os.path.realpath(os.path.expanduser("~"))


def inside_home(path):
    h = home()
    return path == h or path.startswith(h + os.sep)


def repo_top(folder):
    """(the main checkout of the git repository at folder, '') or (None, why). A worktree gives its main checkout."""
    if not isinstance(folder, str) or not folder.strip() or "\x00" in folder:
        return None, "Choose a project folder."
    path = os.path.realpath(os.path.expanduser(folder.strip()))
    if not os.path.isdir(path):
        return None, "%s is not a folder." % path
    code, so, _ = run(["git", "-C", path, "rev-parse", "--path-format=absolute", "--git-common-dir"])
    if code != 0 or not so.strip():
        return None, "%s is not a git repository. Choose the project's own folder (the one with .git in it)." % path
    return os.path.dirname(so.strip().rstrip("/")), ""


def browse(path):
    """The sub-folders of a folder inside the home folder: {path, parent, git, dirs: [{name, git}]} or {problem}."""
    p = os.path.realpath(os.path.expanduser(path)) if isinstance(path, str) and path.strip() else home()
    if not inside_home(p):
        return {"problem": "Only folders inside your home folder can be browsed. Type the path instead."}
    try:
        names = sorted(n for n in os.listdir(p) if not n.startswith("."))
    except OSError as e:
        return {"problem": "Cannot read %s: %s" % (p, e.strerror)}
    dirs = []
    for n in names:
        full = os.path.join(p, n)
        if os.path.isdir(full) and not os.path.islink(full):
            dirs.append({"name": n, "git": os.path.exists(os.path.join(full, ".git"))})
        if len(dirs) >= BROWSE_LIMIT:
            break
    return {"path": p, "parent": os.path.dirname(p) if p != home() else None, "git": os.path.exists(os.path.join(p, ".git")), "dirs": dirs}


# ---------------------------------------------------------------- values

def clean_values(values, config_exists):
    """(clean dict, problems). With a factory.yaml already in the project nothing is asked for and init changes none of it."""
    if config_exists:
        return {}, []
    if not isinstance(values, dict):
        return {}, ["The form is empty."]
    clean, problems = {}, []
    for key, (_, optional, pattern, say) in FIELDS.items():
        v = values.get(key)
        v = v.strip() if isinstance(v, str) else ""
        if not v:
            if not optional:
                problems.append("%s is needed." % key.replace("_", " "))
            continue
        if not pattern.match(v):
            problems.append("%s: use %s." % (key.replace("_", " "), say))
        else:
            clean[key] = v
    return clean, problems


def flags(clean):
    out = []
    for key, v in clean.items():
        out += [FIELDS[key][0], v]
    return out


def init_command(engine, repo, clean, from_tree=False):
    """The init command line: a list, never a shell string."""
    cmd = ["/bin/bash", os.path.join(engine, "scripts", "factory-init.sh"), "--project", repo, "--yes"] + flags(clean)
    return cmd + (["--from-working-tree"] if from_tree else [])


def confirm_reason(repo, clean, config_exists):
    """The text of the macOS prompt: the folder and the commands that will be saved."""
    if config_exists:
        saved = "no commands are saved: the project's own factory.yaml is used"
    else:
        saved = "commands saved: install=%s; test=%s; lint=%s" % tuple(clean.get(k) or "(none)" for k in ("install", "test", "lint"))
    return "Bullet Farm setup: add the project in %s. %s. This writes files in that folder and installs launchd jobs on this Mac." % (repo, saved)


# ---------------------------------------------------------------- what init would do

def config_path(repo):
    return os.path.join(repo, "factory.yaml")


def read_config_text(repo):
    try:
        with open(config_path(repo), encoding="utf-8") as f:
            return f.read(MAX_CONFIG_TEXT)
    except OSError:
        return None


def detect(engine, repo, slug=None):
    """What init would offer as defaults, plus the Linear connection state (the Keychain items found or not)."""
    cmd = ["/bin/bash", os.path.join(engine, "scripts", "factory-detect.sh"), "--project", repo, "--linear"] + (["--slug", slug] if slug else [])
    code, so, se = run(cmd, timeout=40)
    if code != 0:
        return {"ok": False, "problem": (se.strip() or "detection failed")[:300]}
    try:
        det = json.loads(so)
    except ValueError:
        return {"ok": False, "problem": "detection printed something unexpected"}
    lin = det.get("linear") or {}
    key_svc = lin.get("key_service") or "%s-linear" % (slug or det.get("slug"))
    app_svc = key_svc + "-app"
    have = lambda svc: run(["security", "find-generic-password", "-s", svc])[0] == 0   # no -w: the value is never read
    read_key, app_key = bool(lin.get("has_key")) or have(key_svc), have(app_svc)
    client_svc = app_svc + "-client"   # BUL-74: <client id>:<client secret>, the one thing to store; the factory fetches the token
    text = read_config_text(repo)
    return {"ok": True, "detected": det, "config_exists": text is not None, "config_text": text,
            "linear": {"credentials": {"service": client_svc, "found": have(client_svc), "command": 'security add-generic-password -s %s -a "$USER" -w' % client_svc},
                       "read_key": {"service": key_svc, "found": read_key, "command": 'security add-generic-password -s %s -a "$USER" -w' % key_svc},
                       "app_key": {"service": app_svc, "found": app_key, "command": 'security add-generic-password -s %s -a "$USER" -w' % app_svc},
                       "teams": lin.get("teams") or [], "owner": lin.get("owner")}}


def files_to_add(repo):
    """[{path, action, commit}]: what init puts in the project folder. commit: the file belongs in a commit (not git-ignored)."""
    out = []

    def ignored(rel):
        return run(["git", "-C", repo, "check-ignore", "-q", rel])[0] == 0

    def add(rel, exists, new_action, have_action):
        out.append({"path": rel, "action": have_action if exists else new_action, "commit": (not exists) and not ignored(rel)})
    add("factory.yaml", os.path.isfile(config_path(repo)), "added", "already there, not changed")
    for h in HOOKS:
        rel = ".claude/hooks/" + h
        add(rel, os.path.exists(os.path.join(repo, rel)), "added", "already there, left alone")
    add(".claude/settings.json", os.path.isfile(os.path.join(repo, ".claude", "settings.json")), "added (the hooks and the push deny rules)",
        "already there, not changed (init prints the diff to apply by hand)")
    return out


def uncommitted(repo):
    """The files init owns that git does not have committed yet (new or changed): what the owner commits. Read only."""
    code, so, _ = run(["git", "-C", repo, "status", "--porcelain", "--untracked-files=all", "--", "factory.yaml", ".claude/hooks", ".claude/settings.json"])
    return [line[3:].strip() for line in so.splitlines() if code == 0 and len(line) > 3]


def preview(engine, repo, clean, config_exists):
    """The config init would write (or the one the project has) and the files it would add. Writes nothing."""
    if config_exists:
        text = read_config_text(repo)
    else:
        code, so, se = run(["/bin/bash", os.path.join(engine, "scripts", "factory-init.sh"), "--project", repo, "--print-config"] + flags(clean), timeout=40)
        if code != 0:
            return {"ok": False, "problems": [(se.strip() or "could not make the config")[:300]]}
        text = so
    files = files_to_add(repo)
    also = ["The factory dir, this project's state and log folders, and its entry in projects.yaml",
            "The Linear statuses and labels the config needs, when missing (init creates them)",
            "The gate job (first project only) and the board sync job, in ~/Library/LaunchAgents"]
    return {"ok": True, "config": text, "files": files, "commit": [f["path"] for f in files if f["commit"]], "also": also}
