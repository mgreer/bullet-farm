#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["websockets>=13,<17"]
# ///
"""Local web view of the whole factory: what is running, the queue, errors, time and model usage, logs, and the config.

    scripts/factory-dashboard.py [--factory-dir DIR] [--port 27272]
    scripts/factory-dashboard.py --config factory.yaml [--state-dir DIR] [--log-dir DIR]     # no registry: one project

Start it with scripts/factory-dashboard.sh, or `uv run --script scripts/factory-dashboard.py`: uv installs Python 3.12 or
newer and the websockets library on first use. It also needs `yq` to read the YAML, which the engine needs anyway. It
reads the files the gate already writes and never writes to them, calls the tracker or reads the Keychain. The one thing
it writes is config (BUL-52, scripts/dashboard/configedit.py): a local factory.yaml, through an allow list of keys and the
gate's own loader, models.local.yaml in a state dir, and (BUL-53) a pull request for a factory.yaml on origin; each save needs the page's token and a macOS password prompt.
The setup page (BUL-75, scripts/dashboard/setupflow.py) also runs `factory init` for a project folder and then the doctor, on this Mac
only, with the same token and prompt (which names the folder and the commands to be saved); it never commits or pushes:

  <factory dir>/projects.yaml                       the registry: the projects, each with its own config and state dir
  <factory dir>/watcher-status.json, watcher.lock/  gate state and the live run (a project's state dir is checked too)
  <state_dir>/runs.jsonl                            one summary line per finished run (cost, tokens, models, time)
  <state_dir>/board-all.json                        the board cache that sync-board.sh keeps (queue, issue links)
  <state_dir>/config.json, models-last-good.json    the config and models the gate last read
  <log_dir>/gate.log, run-*.log, run-*.procedures/  gate events, stream-json run logs
  ~/Library/LaunchAgents/*.plist                    the gate jobs (FACTORY_DASHBOARD_LAUNCH_AGENTS overrides the folder)

With a registry the shared gate logs to global.log_dir, so that directory is read as well, one project's lines at a time.

It binds to 127.0.0.1 and ::1 only (never a network interface) and refuses requests whose Host header is not a loopback
name or bulletfarm.localhost (DNS rebinding). Port 27272 by default; docs/factory/dashboard.md.
One server on one port serves the page, the HTTP API and a WebSocket (/ws) that pushes a message when a watched file
changes; it refuses a WebSocket upgrade unless both Host and Origin are loopback names on its own port.
The page is built from scripts/dashboard/web (React, Mantine) into scripts/dashboard/dist. Design notes: docs/factory/dashboard.md.
"""
import argparse
import glob
import hmac
import json
import os
import plistlib
import queue
import re
import secrets
import signal
import socket
import subprocess
import sys
import threading
import time
import traceback
from datetime import datetime, timedelta, timezone
from urllib.parse import parse_qs, urlparse

try:
    from websockets.datastructures import Headers
    from websockets.exceptions import ConnectionClosed
    from websockets.http11 import Response
    from websockets.sync.server import serve
except ImportError:  # run with plain python: say what to do instead of a traceback
    sys.exit("factory-dashboard: the websockets library is missing. Start the dashboard with scripts/factory-dashboard.sh "
             "(or `uv run --script scripts/factory-dashboard.py`); uv installs it. Install uv: https://docs.astral.sh/uv/")

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "dashboard"))
import configedit  # noqa: E402  (config editing; scripts/dashboard/configedit.py)
import flow  # noqa: E402  (flow metrics; scripts/dashboard/flow.py)
import setupflow  # noqa: E402  (guided setup; scripts/dashboard/setupflow.py)
# The built page (npm run build in scripts/dashboard/web writes it here); the installer copies it next to this script.
# FACTORY_DASHBOARD_DIST names another build folder, for tests. Only files under <build>/assets and index.html are served.
DIST = os.path.abspath(os.environ.get("FACTORY_DASHBOARD_DIST") or os.path.join(HERE, "dashboard", "dist"))
PAGE = os.path.join(DIST, "index.html")
ASSET_NAME_RE = re.compile(r"^[A-Za-z0-9._-]+$")
ASSET_TYPES = {".js": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8", ".svg": "image/svg+xml",
               ".png": "image/png", ".webmanifest": "application/manifest+json", ".ico": "image/x-icon", ".json": "application/json", ".map": "application/json"}
NO_BUILD_HELP = ("The dashboard page is not built here (no %s).\n"
                 "Build it with Node 24:  cd %s && npm ci --ignore-scripts && npm run build\n"
                 "or install the dashboard (it builds and installs the page):  scripts/install-dashboard.sh\n")
WEB_DIR = os.path.join(HERE, "dashboard", "web")


def read_asset(path):
    """/assets/<name> -> bytes and content type, or None. Only a plain file directly inside <build>/assets is served."""
    name = path[len("/assets/"):]
    if not ASSET_NAME_RE.match(name) or name.startswith("."):
        return None
    root = os.path.realpath(os.path.join(DIST, "assets"))
    full = os.path.realpath(os.path.join(root, name))
    if os.path.dirname(full) != root or not os.path.isfile(full):
        return None
    ctype = ASSET_TYPES.get(os.path.splitext(name)[1].lower())
    if not ctype:
        return None
    with open(full, "rb") as f:
        return f.read(), ctype

LOG_NAME_RE = re.compile(r"^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$")
SHARED = "shared"  # log names under this prefix come from the shared gate's log dir
DEFAULT_SHARED_LOG_DIR = "~/Library/Logs/bullet-farm-watcher"  # keep in step with factory-gate.sh
LINE_RE = re.compile(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (?:\[([a-z0-9-]+)\] )?(.*)$")
SIZE_CAP_BYTES = 2_000_000  # most a single /api/log call returns


def expand(p):
    return os.path.expanduser(p) if p else p


def read_json(path, default=None):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def read_text(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return None


def read_jsonl(path):
    out = []
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                try:
                    v = json.loads(line)
                except ValueError:
                    continue
                if isinstance(v, dict):
                    out.append(v)
    except OSError:
        pass
    return out


def iso_to_epoch(s):
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except (AttributeError, ValueError):
        return None


def epoch_to_iso(t):
    return datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def day(iso):
    """The local calendar day of a UTC timestamp: gate.log is in local time, and so is the reader."""
    t = iso_to_epoch(iso)
    return "" if t is None else datetime.fromtimestamp(t).strftime("%Y-%m-%d")


# ---------------------------------------------------------------- config

_cfg_cache = {}


def load_config(path):
    """A YAML file -> dict, via yq (the engine's own parser). Returns ({}, problem) when it cannot.
    Cached by (mtime, size), so a page that polls every few seconds does not start yq each time, and a changed file shows."""
    if not path or not os.path.isfile(path):
        return {}, "no factory.yaml at %s" % path
    try:
        st = os.stat(path)
    except OSError as e:
        return {}, "could not read %s: %s" % (path, e)
    key = (st.st_mtime_ns, st.st_size)
    hit = _cfg_cache.get(path)
    if hit and hit[0] == key:
        return hit[1]
    res = _run_yq(path)
    _cfg_cache[path] = (key, res)
    return res


def _run_yq(path):
    try:
        out = subprocess.run(["yq", "-o=json", ".", path], capture_output=True, text=True, timeout=15)
    except (OSError, subprocess.TimeoutExpired) as e:
        return {}, "could not run yq: %s" % e
    if out.returncode != 0:
        return {}, "yq could not parse the file"
    try:
        v = json.loads(out.stdout)
    except ValueError:
        return {}, "yq printed invalid JSON"
    if not isinstance(v, dict):
        return {}, "%s: the top level must be a mapping" % os.path.basename(path)
    return v, None


def dig(cfg, dotted, default=None):
    """cfg['a']['b'] for 'a.b', or default when a step is missing or not a mapping."""
    for k in dotted.split("."):
        if not isinstance(cfg, dict) or cfg.get(k) is None:
            return default
        cfg = cfg[k]
    return cfg


def dig_map(cfg, dotted):
    v = dig(cfg, dotted, {})
    return v if isinstance(v, dict) else {}


def config_problems(cfg):
    """What the dashboard itself needs from a project's config; the gate's loader checks far more."""
    return ["%s: required key is missing" % k for k in ("project.name", "project.slug", "tracker.team_key") if not dig(cfg, k)]


def config_diff(disk, gate, prefix=""):
    """Dotted keys the file on disk sets to something other than what the gate last read. The gate's copy has defaults
    filled in, so a key only the gate has is not a difference."""
    out = []
    for k, v in disk.items():
        if k not in gate:
            out.append(prefix + k)
        elif isinstance(v, dict) and isinstance(gate[k], dict):
            out += config_diff(v, gate[k], prefix + k + ".")
        elif v != gate[k]:
            out.append(prefix + k)
    return out


DEFAULT_STATUSES = {"ready_to_implement": "Ready to implement", "in_progress": "In Progress", "in_review": "In Review",
                    "ready": "Ready", "needs_action": "Needs action", "done": "Done", "spec": "Spec"}


def canon(p):
    return os.path.realpath(expand(p)) if p else ""


class Setup:
    """One project: its config, folders and tracker. Built per request from the files, so a change shows."""

    def __init__(self, slug, config_path, config_origin, state_dir, global_dir, repo="", shared_log_dir=None,
                 own_prefix="", in_registry=False, log_override=None):
        self.cfg, self.problem = load_config(config_path)
        self.disk_cfg = self.cfg
        self.config_path, self.config_origin, self.repo, self.in_registry = config_path, config_origin, repo, in_registry
        self.own_prefix = own_prefix
        self.state_dir = os.path.normpath(expand(state_dir))
        self.global_dir = os.path.normpath(global_dir)
        gate_cfg = read_json(os.path.join(self.state_dir, "config.json")) or read_json(os.path.join(self.state_dir, "config.lastgood.json"))
        self.gate_cfg = gate_cfg if isinstance(gate_cfg, dict) else None
        self.problems = [self.problem] if self.problem else []
        if self.problem and self.gate_cfg:  # the file is gone or broken: the gate's last copy keeps links and names working
            self.cfg = self.gate_cfg
            self.problems[0] += "; showing the config the gate last read"
        elif not self.problem:
            self.problems += config_problems(self.cfg)
        cfg_slug = dig(self.cfg, "project.slug")
        if slug is None:
            slug = cfg_slug or "factory"
        elif cfg_slug and cfg_slug != slug:
            self.problems.append("project.slug is %s in the config but %s in the registry" % (cfg_slug, slug))
        self.slug = slug
        self.name = dig(self.cfg, "project.name", slug)
        self.team_key = dig(self.cfg, "tracker.team_key", "")
        self.workspace_url = (dig(self.cfg, "tracker.workspace_url", "") or "").rstrip("/")
        self.github = dig(self.cfg, "project.github", "")
        self.statuses = dict(DEFAULT_STATUSES, **dig_map(self.cfg, "tracker.statuses"))
        self.labels = dig_map(self.cfg, "tracker.labels")
        self.claim_text = dig(self.cfg, "tracker.claim_text") or "Claimed"
        self.tick_seconds = dig(self.cfg, "limits.tick_seconds", 120)
        self.sizes = dig_map(self.cfg, "sizes.caps_minutes")
        self.log_dir = expand(log_override) if log_override else expand(
            dig(self.cfg, "paths.log_dir") or "~/Library/Logs/%s-watcher" % slug)
        self.shared_log_dir = shared_log_dir if shared_log_dir and canon(shared_log_dir) != canon(self.log_dir) else None

    def log_roots(self):
        """(prefix, directory) of every log dir this project's gate lines and run logs can be in."""
        return [(self.own_prefix, self.log_dir)] + ([(SHARED, self.shared_log_dir)] if self.shared_log_dir else [])

    def issue_url(self, key):
        return "%s/issue/%s" % (self.workspace_url, key) if self.workspace_url and key else None


def single_setup(args):
    """The one project of a factory.yaml, with no registry (the flags override what the file says)."""
    cfg_path = os.path.abspath(expand(args.config or os.environ.get("FACTORY_CONFIG") or "factory.yaml"))
    cfg, _ = load_config(cfg_path)
    slug = dig(cfg, "project.slug", "factory")
    state = os.path.normpath(expand(args.state_dir or dig(cfg, "paths.state_dir") or "~/Library/Application Support/%s" % slug))
    gd = expand(args.global_dir) if args.global_dir else None
    if not gd:
        parent = os.path.dirname(state.rstrip("/"))
        gd = os.path.dirname(parent) if os.path.basename(parent) == "projects" else state
    return Setup(None, cfg_path, "factory.yaml", state, os.path.normpath(gd), repo=expand(dig(cfg, "project.repo_path", "")),
                 log_override=args.log_dir)


def shared_dir_of(reg):
    g = reg.get("global")
    return expand((g.get("log_dir") if isinstance(g, dict) else None) or DEFAULT_SHARED_LOG_DIR)


def registry_setups(global_dir, reg):
    """(setups, problems) from a parsed registry. A bad entry is a problem and the rest still load."""
    problems, setups, seen = [], [], set()
    entries = reg.get("projects")
    if not isinstance(entries, list) or not entries:
        return [], ["the registry's projects must be a non-empty list"]
    for n, e in enumerate(entries, 1):
        slug = e.get("slug") if isinstance(e, dict) else None
        if not isinstance(slug, str) or not re.match(r"^[a-z0-9-]+$", slug):
            problems.append("registry entry %d needs a slug of [a-z0-9-]+" % n)
            continue
        if slug in seen:
            problems.append("registry: slug %s is listed twice; the second entry is ignored" % slug)
            continue
        seen.add(slug)
        if not isinstance(e.get("repo"), str) or not e["repo"]:
            problems.append("registry: %s needs a repo" % slug)
            continue
        repo = expand(e["repo"])
        explicit = isinstance(e.get("config"), str) and e["config"]
        cfg_path = expand(e["config"]) if explicit else os.path.join(repo, "factory.yaml")
        state = e["state_dir"] if isinstance(e.get("state_dir"), str) and e["state_dir"] else os.path.join(global_dir, "projects", slug)
        setups.append(Setup(slug, cfg_path, "the registry's config: entry" if explicit else "factory.yaml in the repository folder",
                            state, global_dir, repo=repo, shared_log_dir=shared_dir_of(reg),
                            own_prefix="project/%s" % slug, in_registry=True))
    return setups, problems


class Factory:
    """What the server was started with. view() reads the registry and the configs again each time."""

    def __init__(self, args, port):
        self.args, self.port = args, port
        self.global_dir = os.path.normpath(expand(args.global_dir)) if args.global_dir else single_setup(args).global_dir
        self.editor = configedit.Editor(HERE, default_for, lambda text: print("factory-dashboard: %s" % text, file=sys.stderr, flush=True))

    def view(self):
        return View(self)


class View:
    """The factory as the files say right now: the projects, the registry's problems and the Mac-wide folders."""

    def __init__(self, f):
        self.factory, self.global_dir = f, f.global_dir
        self.registry_path = os.path.join(self.global_dir, "projects.yaml")
        self.registry_problems, self.reg, self.setups = [], {}, []
        self.mode = "registry" if os.path.isfile(self.registry_path) else "single"
        self.shared_log_dir = None
        if self.mode == "registry":
            self.reg, p = load_config(self.registry_path)
            if p:
                self.registry_problems.append("the registry %s: %s" % (self.registry_path, p))
            else:
                self.setups, probs = registry_setups(self.global_dir, self.reg)
                self.registry_problems += probs
                self.shared_log_dir = shared_dir_of(self.reg)
            if not self.setups and (f.args.config or os.environ.get("FACTORY_CONFIG")):
                self.registry_problems.append("showing the one project of factory.yaml instead")
                self.mode = "single"
        if self.mode == "single":
            self.setups = [single_setup(f.args)]
        self.by_slug = {s.slug: s for s in self.setups}
        self.remote = remote_setting(self.reg if self.mode == "registry" else None, self.setups)  # (host, login) or None
        self.tick_seconds = min([s.tick_seconds for s in self.setups if isinstance(s.tick_seconds, int)] or [120])

    def select(self, sel):
        """The projects a request is about: all, or the one named. KeyError for a name that is not a project."""
        if not sel or sel == "all":
            return self.setups
        return [self.by_slug[sel]]

    def next_cursor(self):
        c = read_text(os.path.join(self.global_dir, "next-project"))
        return c if c in self.by_slug else (self.setups[0].slug if self.setups else None)

    def rotation(self):
        """Project slugs in the order the gate visits them this tick: from the cursor, round and round."""
        order = [s.slug for s in self.setups]
        c = self.next_cursor()
        i = order.index(c) if c in order else 0
        return order[i:] + order[:i]


# ---------------------------------------------------------------- run logs (stream-json)

ACT_GROUPS, ACT_CALLS, ACT_CHARS = 30, 50, 2000


def _clip(text):
    """Keep at most ACT_CHARS characters; say how many were left out."""
    text = text.strip()
    if len(text) <= ACT_CHARS:
        return text
    return "%s ... (%d more characters left out)" % (text[:ACT_CHARS], len(text) - ACT_CHARS)


class _Feed:
    """Latest activity of a run as groups: an annotation (main-run text) or a subagent start opens a group; tool calls
    belong to the group open when they were made, or, for a subagent's calls, to the group its start opened. Calls
    before the first title go in 'Starting'. Bounded while it is built: the last ACT_GROUPS groups, the last ACT_CALLS
    calls each. A group's id is its position in the run, so it stays the same as the feed grows or is trimmed."""

    def __init__(self):
        self.groups, self.by_id, self.agent_group = [], {}, {}
        self.n = 0
        self.dropped = 0

    def open(self, title, kind, stamp, tool_id=None):
        g = {"id": "g%d" % self.n, "kind": kind, "title": _clip(title), "started_at": stamp,
             "call_count": 0, "calls": []}
        self.n += 1
        self.groups.append(g)
        self.by_id[g["id"]] = g
        if tool_id:
            self.agent_group[tool_id] = g["id"]
        if len(self.groups) > ACT_GROUPS:
            old = self.groups.pop(0)
            self.by_id.pop(old["id"], None)
            self.dropped += 1
        return g

    def call(self, name, detail, stamp, parent=None):
        gid = self.agent_group.get(parent) if parent else None
        if gid:
            g = self.by_id.get(gid)
            if g is None:  # its group was trimmed away
                return
        elif self.groups:
            g = self.groups[-1]
        else:
            g = self.open("Starting", "start", stamp)
        g["call_count"] += 1
        g["calls"].append({"name": name, "detail": _clip(detail), "at": stamp})
        if len(g["calls"]) > ACT_CALLS:
            g["calls"].pop(0)

    def out(self):
        for g in self.groups:
            g["omitted_calls"] = g["call_count"] - len(g["calls"])
        return {"groups": self.groups, "omitted_groups": self.dropped}


_run_cache = {}


def scan_run_log(path):
    """Summarise a stream-json run log: tool counts, subagents, live token use per model, last activity, plan usage.
    Cached by (mtime, size), so polling a big finished log is cheap."""
    try:
        st = os.stat(path)
    except OSError:
        return None
    key = (st.st_mtime, st.st_size)
    hit = _run_cache.get(path)
    if hit and hit[0] == key:
        return hit[1]
    tools, models, subagents = {}, {}, []
    sub_by_id, pending_end = {}, []  # agent tool_use_id -> its row; rows ended by a notification, waiting for a timestamp
    feed = _Feed()
    seen_msgs = set()
    rate, result, last_text = None, None, ""
    events = 0
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                try:
                    j = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(j, dict):
                    continue
                events += 1
                t = j.get("type")
                if pending_end and isinstance(j.get("timestamp"), str):
                    # A task notification has no timestamp: the agent's end is the next event that has one.
                    for sub in pending_end:
                        sub["ended_at"] = j["timestamp"]
                    pending_end = []
                if t == "assistant":
                    msg = j.get("message", {})
                    mid, model, u = msg.get("id"), msg.get("model"), msg.get("usage") or {}
                    if mid and mid not in seen_msgs and model:
                        seen_msgs.add(mid)
                        # No output count: these events carry only a partial one; the run's result has the real total.
                        m = models.setdefault(model, {"input_tokens": 0, "cache_read_tokens": 0, "cache_creation_tokens": 0})
                        m["input_tokens"] += u.get("input_tokens", 0) or 0
                        m["cache_read_tokens"] += u.get("cache_read_input_tokens", 0) or 0
                        m["cache_creation_tokens"] += u.get("cache_creation_input_tokens", 0) or 0
                    stamp = j.get("timestamp") if isinstance(j.get("timestamp"), str) else None
                    parent = j.get("parent_tool_use_id")
                    for c in msg.get("content", []) if isinstance(msg.get("content"), list) else []:
                        if not isinstance(c, dict):
                            continue
                        if c.get("type") == "tool_use":
                            name = c.get("name", "?")
                            tools[name] = tools.get(name, 0) + 1
                            inp = c.get("input") or {}
                            if name in ("Task", "Agent"):
                                sub = {"type": inp.get("subagent_type") or "agent",
                                       "description": inp.get("description") or "",
                                       "started_at": stamp, "ended_at": None, "status": "running",
                                       "background": inp.get("run_in_background") is True}
                                subagents.append(sub)
                                if c.get("id"):
                                    sub_by_id[c["id"]] = sub
                                feed.open("%s: %s" % (sub["type"], sub["description"]) if sub["description"] else sub["type"],
                                          "agent", stamp, c.get("id"))
                            else:
                                detail = inp.get("command") or inp.get("file_path") or inp.get("pattern") \
                                    or inp.get("url") or inp.get("description") or ""
                                feed.call(name, str(detail), stamp, parent)
                        elif c.get("type") == "text" and c.get("text", "").strip():
                            if not parent:  # a subagent's own words are not an annotation of the main run
                                last_text = c["text"].strip()
                                feed.open(last_text, "text", stamp)
                elif t == "user":
                    stamp = j.get("timestamp") if isinstance(j.get("timestamp"), str) else None
                    content = (j.get("message") or {}).get("content") if isinstance(j.get("message"), dict) else None
                    for c in content if isinstance(content, list) else []:
                        sub = sub_by_id.get(c.get("tool_use_id")) if isinstance(c, dict) and c.get("type") == "tool_result" else None
                        # A background agent's tool_result is only its launch: the task notification ends it.
                        if sub and sub["status"] == "running" and not sub["background"] and not j.get("parent_tool_use_id"):
                            sub["status"] = "stopped" if c.get("is_error") else "done"
                            sub["ended_at"] = stamp
                elif t == "system":
                    sub = sub_by_id.get(j.get("tool_use_id"))
                    if sub and j.get("subtype") == "task_started" and j.get("task_type") == "local_agent" \
                            and j.get("is_backgrounded") is True:
                        sub["background"] = True
                    elif sub and j.get("subtype") == "task_notification" and sub["status"] == "running" \
                            and isinstance(j.get("status"), str):
                        sub["status"] = "done" if j["status"] == "completed" else "stopped"
                        pending_end.append(sub)
                elif t == "rate_limit_event":
                    rate = j.get("rate_limit_info")
                elif t == "result":
                    result = {k: j.get(k) for k in ("subtype", "is_error", "total_cost_usd", "duration_ms",
                                                    "num_turns", "result")}
                    if isinstance(result.get("result"), str):
                        result["result"] = result["result"][:600]
    except OSError:
        return None
    info = {"events": events, "tools": tools, "subagents": subagents[-30:], "subagent_count": len(subagents),
            "models": models, "feed": feed.out(), "last_text": last_text[:600],
            "rate_limit": rate, "result": result, "updated_at": epoch_to_iso(st.st_mtime), "size": st.st_size}
    _run_cache[path] = (key, info)
    return info


def pretty_run_log(text):
    """stream-json -> readable lines. Lines that are not JSON pass through (the gate appends 'exit N', 'killed: ...')."""
    out = []
    for line in text.splitlines():
        try:
            j = json.loads(line)
        except ValueError:
            j = None
        if not isinstance(j, dict):
            out.append(line)
            continue
        t = j.get("type")
        if t == "assistant":
            for c in j.get("message", {}).get("content", []) or []:
                if c.get("type") == "text":
                    out.append("assistant: " + c.get("text", ""))
                elif c.get("type") == "tool_use":
                    out.append("tool: %s %s" % (c.get("name"), json.dumps(c.get("input"), ensure_ascii=False)[:400]))
        elif t == "user":
            content = j.get("message", {}).get("content")
            if isinstance(content, list):
                for c in content:
                    if c.get("type") == "tool_result":
                        body = c.get("content")
                        if isinstance(body, list):
                            body = " ".join(x.get("text", "") for x in body if isinstance(x, dict))
                        out.append("  result%s: %s" % (" (error)" if c.get("is_error") else "",
                                                       str(body or "").replace("\n", "\n    ")[:600]))
        elif t == "result":
            out.append("== result: %s cost=$%s turns=%s ==" % (j.get("subtype"), j.get("total_cost_usd"), j.get("num_turns")))
        elif t == "system" and j.get("subtype") == "init":
            out.append("== session start, model %s ==" % j.get("model"))
    return "\n".join(out)


# ---------------------------------------------------------------- gate.log

SEVERITY = [
    ("error", re.compile(r"\berror:|\bfailed\b|\bkilled\b|couldn't|Could not|not found in Keychain|no run started|"
                         r"no usable config", re.I)),
    ("warn", re.compile(r"\bwarning:|usage limit|back-off|run failures|stopping park|orphan|released claim|template error|"
                        r"config invalid|last good|without a registry|not found; skipped|^config: (?!loaded)|"
                        r"moved to|left as is|stuck|stale", re.I)),
]
KINDS = [
    ("network", re.compile(r"curl: \(|Could not resolve|connection reset|timed out|git fetch failed|gh .* failed", re.I)),
    ("usage-limit", re.compile(r"usage limit|spend limit|back-off", re.I)),
    ("run-failures", re.compile(r"run failures", re.I)),
    ("run-killed", re.compile(r"killed watcher run", re.I)),
    ("orphan/park", re.compile(r"orphan|parked|park attempts|released claim|unfinished", re.I)),
    ("config/template", re.compile(r"config|template|models:|registry|no run started", re.I)),
    ("tracker-write", re.compile(r"write|Linear API", re.I)),
]
GAP_RE = re.compile(r"^sleep gap: no gate tick for (\d+) min")


def classify(msg):
    if msg.startswith("sleep gap"):
        return "info", "sleep"
    sev = next((s for s, rx in SEVERITY if rx.search(msg)), None)
    if sev is None:
        return "info", None
    kind = next((k for k, rx in KINDS if rx.search(msg)), "other")
    return sev, kind


def parse_gate_log(path, source="", max_lines=6000):
    lines = []
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            raw = f.readlines()[-max_lines:]
    except OSError:
        return []
    for line in raw:
        m = LINE_RE.match(line.rstrip("\n"))
        if not m:
            continue
        ts, slug, msg = m.groups()
        try:
            epoch = time.mktime(time.strptime(ts, "%Y-%m-%d %H:%M:%S"))
        except ValueError:
            continue
        sev, kind = classify(msg)
        lines.append({"t": epoch_to_iso(epoch), "epoch": epoch, "slug": slug, "msg": msg, "sev": sev, "kind": kind,
                      "source": source})
    return lines


def gate_events(view, setups):
    """The gate lines of these projects and the Mac-wide ones, oldest first, each with its `project` (None: the whole Mac).
    A shared gate prefixes project lines with [slug]; a line without one in a project's own log dir is that project's,
    in the shared dir it is the Mac's. A sleep gap belongs to the whole Mac but carries whichever slug ticked first."""
    out, done = [], set()
    want = {s.slug for s in setups}
    for s in setups:
        for prefix, root in s.log_roots():
            if canon(root) in done:
                continue
            done.add(canon(root))
            for g in parse_gate_log(os.path.join(root, "gate.log"), "shared" if prefix == SHARED else ""):
                if g["kind"] == "sleep":
                    g["project"] = None
                elif g["slug"]:
                    g["project"] = g["slug"]
                else:
                    g["project"] = None if prefix == SHARED else s.slug
                if g["project"] is None or g["project"] in want:
                    out.append(g)
    return sorted(out, key=lambda g: g["epoch"])


def sleep_by_day(gate_lines):
    """Seconds without a gate tick per local day. Two gates can log the same gap, so overlaps count once."""
    spans = []
    for g in gate_lines:
        m = GAP_RE.match(g["msg"])
        if m:
            spans.append((g["epoch"] - int(m.group(1)) * 60, g["epoch"]))
    merged = []
    for a, b in sorted(spans):
        if merged and a <= merged[-1][1]:
            merged[-1][1] = max(merged[-1][1], b)
        else:
            merged.append([a, b])
    days = {}
    for a, b in merged:
        while a < b:
            d = datetime.fromtimestamp(a).date()
            midnight = time.mktime((d + timedelta(days=1)).timetuple())
            end = min(b, midnight)
            days[d.isoformat()] = days.get(d.isoformat(), 0) + (end - a)
            a = end
    return days


# ---------------------------------------------------------------- board / queue

def issue_from_board(raw, setup):
    comments = (raw.get("comments") or {}).get("nodes") or []
    claim_rx = re.compile(re.escape(setup.claim_text), re.I)
    claimed = [iso_to_epoch(c.get("createdAt")) for c in comments if claim_rx.search(c.get("body", "")[:40])]
    claimed = [c for c in claimed if c]
    prs = [a.get("url") for a in (raw.get("attachments") or {}).get("nodes") or [] if "/pull/" in (a.get("url") or "")]
    return {
        "key": raw.get("identifier"), "title": raw.get("title"), "url": raw.get("url") or setup.issue_url(raw.get("identifier")),
        "state": (raw.get("state") or {}).get("name"),
        "labels": [l.get("name") for l in (raw.get("labels") or {}).get("nodes") or []],
        "created_at": raw.get("createdAt"), "completed_at": raw.get("completedAt"), "first_claim_at": epoch_to_iso(min(claimed)) if claimed else None,
        "prs": prs, "project": setup.slug,
        "tracker_project": (raw.get("project") or {}).get("name") if isinstance(raw.get("project"), dict) else None,
    }


def board(setup):
    path = os.path.join(setup.state_dir, "board-all.json")
    data = read_json(path)
    if not isinstance(data, list):
        return {"issues": [], "as_of": None, "missing": True}
    try:
        as_of = epoch_to_iso(os.stat(path).st_mtime)
    except OSError:
        as_of = None
    issues = [issue_from_board(i, setup) for i in data if isinstance(i, dict)]
    # Claims the gate could not park (state_dir/park-stuck) show as Needs action, as on the board note.
    stuck = set((read_text(os.path.join(setup.state_dir, "park-stuck")) or "").split())
    st = setup.statuses
    for i in issues:
        if (i["key"] in stuck and i["state"] in (st["in_progress"], st["in_review"])
                and setup.labels.get("watcher", "watcher") in i["labels"]):
            i["state"] = st["needs_action"]
    return {"issues": issues, "as_of": as_of, "missing": False}


# ---------------------------------------------------------------- live state

def pid_alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except (OSError, ValueError):
        return False


def read_lock(view, lock_parent, owner):
    """The run holding <lock_parent>/watcher.lock, or None. `owner` is the project whose own gate keeps that lock."""
    lock = os.path.join(lock_parent, "watcher.lock")
    if not os.path.isdir(lock):
        return None
    info = (read_text(os.path.join(lock, "info")) or "").split("\t")
    meta = read_json(os.path.join(lock, "meta"), {})
    meta = meta if isinstance(meta, dict) else {}
    log_path = read_text(os.path.join(lock, "log"))
    cap = (read_text(os.path.join(lock, "cap")) or "").split("\t")
    started = int(info[1]) if len(info) > 1 and info[1].isdigit() else None
    slept = read_text(os.path.join(lock, "slept"))  # seconds
    # The gate writes meta only after preparing the run: until then a shared lock could be any project's.
    project = meta.get("project") or (owner.slug if owner else None)
    run = {"pid": info[0] if info else None, "alive": pid_alive(info[0]) if info and info[0] else False,
           "started_at": epoch_to_iso(started) if started else None,
           "elapsed_seconds": int(time.time() - started) if started else None,
           "cap_minutes": int(cap[0]) if cap and cap[0].isdigit() else None,
           "size": cap[1] if len(cap) > 1 else None, "slept_seconds": int(slept) if slept and slept.isdigit() else 0,
           "id": meta.get("id"), "kind": meta.get("kind"), "project": project, "starting": not meta,
           "issues": meta.get("issues") or [], "log": None}
    setup = view.by_slug.get(project)
    if setup and log_path and os.path.isfile(log_path):
        run["log"] = log_name(setup, log_path)
        run["progress"] = scan_run_log(log_path)
        try:
            run["idle_seconds"] = int(time.time() - os.stat(log_path).st_mtime)
        except OSError:
            pass
    return run


def merge_status(statuses, tick_seconds):
    """One status from the gates' files. A shared gate and a project's own gate each write one: among those written
    within a few ticks of the newest, busy beats back-off beats idle."""
    if not statuses:
        return None
    seen = [(iso_to_epoch(s.get("checked_at")) or 0, s) for s in statuses]
    newest = max(t for t, _ in seen)
    rank = {"busy": 2, "backoff": 1}
    return max((x for x in seen if newest - x[0] <= 4 * tick_seconds),
               key=lambda x: (rank.get(x[1].get("state"), 0), x[0]))[1]


def live_state(view, setups):
    """The Mac's lock and status (shown whichever projects are chosen) and the runs of the chosen projects. Another
    project's run is only mentioned, with no issues or log. A shared gate keeps its lock and status in the factory dir;
    a project's own gate keeps them in its state dir."""
    want = {s.slug for s in setups}
    owners = {}
    for s in view.setups:
        if view.mode == "single" or os.path.normpath(s.state_dir) != view.global_dir:
            owners.setdefault(os.path.normpath(s.state_dir), s)
    dirs = list(dict.fromkeys([view.global_dir] + [os.path.normpath(s.state_dir) for s in view.setups]))
    statuses, ticks, runs, other = [], [], [], None
    for d in dirs:
        st = read_json(os.path.join(d, "watcher-status.json"))
        if isinstance(st, dict):
            statuses.append(st)
        last = read_text(os.path.join(d, "last-tick"))
        if last and last.isdigit():
            ticks.append(int(last))
        owner = owners.get(d) or (view.setups[0] if view.mode == "single" and view.setups else None)
        run = read_lock(view, d, owner)
        if run is None:
            continue
        # a shared lock without meta is a run being prepared: whose it is is not known yet
        if run["starting"] and view.mode == "registry" and d == view.global_dir:
            run["project"] = None
        if run["project"] in want:
            runs.append(run)
        else:
            other = {"project": run["project"], "started_at": run["started_at"]}
    for r in runs:
        r["name"] = view.by_slug[r["project"]].name
    return {"status": merge_status(statuses, view.tick_seconds), "runs": runs, "other": other, "now": epoch_to_iso(time.time()),
            "last_tick_age": int(time.time() - max(ticks)) if ticks else None, "tick_seconds": view.tick_seconds}


# ---------------------------------------------------------------- series for the graphs

def build_series(setups, runs, gate_lines, issues):
    """The graphs' data over these projects. Totals add up across projects; each day also says how much came from each."""
    by = {s.slug: s for s in setups}
    by_day = {}

    def d(k):
        return by_day.setdefault(k, {"day": k, "cost": 0.0, "runs": 0, "busy_seconds": 0, "failed": 0,
                                     "errors": 0, "warnings": 0, "sleep_minutes": 0, "done": 0, "by_model": {}, "by_project": {}})

    def bp(x, slug):
        return x["by_project"].setdefault(slug, {"cost": 0.0, "output_tokens": 0, "runs": 0, "done": 0})
    for r in runs:
        k = day(r.get("started_at") or r.get("ended_at"))
        if not k:
            continue
        x = d(k)
        p = bp(x, r.get("project"))
        x["runs"] += 1
        p["runs"] += 1
        x["cost"] += r.get("cost_usd") or 0
        p["cost"] += r.get("cost_usd") or 0
        x["busy_seconds"] += r.get("wall_seconds") or 0
        if r.get("exit") not in (0, None):
            x["failed"] += 1
        for m, u in (r.get("by_model") or {}).items():
            bm = x["by_model"].setdefault(m, {"cost": 0.0, "output_tokens": 0, "input_tokens": 0,
                                              "cache_read_tokens": 0, "cache_creation_tokens": 0})
            bm["cost"] += u.get("cost_usd") or 0
            p["output_tokens"] += u.get("output_tokens") or 0
            for f in ("output_tokens", "input_tokens", "cache_read_tokens", "cache_creation_tokens"):
                bm[f] += u.get(f) or 0
    for g in gate_lines:
        if g["sev"] == "error":
            d(day(g["t"]))["errors"] += 1
        elif g["sev"] == "warn":
            d(day(g["t"]))["warnings"] += 1
    for k, seconds in sleep_by_day(gate_lines).items():
        d(k)["sleep_minutes"] = int(seconds // 60)
    done = {p: s.statuses["done"] for p, s in by.items()}
    for i in issues:
        if i["state"] == done.get(i["project"]) and i["completed_at"]:
            x = d(day(i["completed_at"]))
            x["done"] += 1
            bp(x, i["project"])["done"] += 1

    # An issue's start is its first run or claim comment. The board cache keeps only the latest comments, so the run
    # records count too; an issue with neither is counted as unplotted.
    first_run = {}
    for r in runs:
        t = iso_to_epoch(r.get("started_at"))
        for k in r.get("issues") or []:
            kk = (r.get("project"), k)
            if t and t < first_run.get(kk, float("inf")):
                first_run[kk] = t
    cycles, unplotted = [], 0
    for i in issues:
        if i["state"] != done.get(i["project"]) or not i["completed_at"]:
            continue
        starts = [t for t in (iso_to_epoch(i["first_claim_at"]), first_run.get((i["project"], i["key"]))) if t]
        a, b = min(starts, default=None), iso_to_epoch(i["completed_at"])
        if a and b and b >= a:
            cycles.append({"key": i["key"], "url": i["url"], "title": i["title"], "hours": round((b - a) / 3600, 2), "project": i["project"],
                           "done_at": i["completed_at"], "size": next((l for l in i["labels"] if l in ("S", "M", "L")), None)})
        else:
            unplotted += 1

    issue_cost = {}
    for r in runs:
        ks = r.get("issues") or []
        s = by.get(r.get("project"))
        for k in ks:
            e = issue_cost.setdefault((r.get("project"), k), {"key": k, "project": r.get("project"), "url": s.issue_url(k) if s else None,
                                                              "cost": 0.0, "seconds": 0, "runs": 0})
            e["cost"] += (r.get("cost_usd") or 0) / len(ks)
            e["seconds"] += (r.get("wall_seconds") or 0) / len(ks)
            e["runs"] += 1
    models = {}
    for r in runs:
        for m, u in (r.get("by_model") or {}).items():
            e = models.setdefault(m, {"model": m, "cost": 0.0, "input_tokens": 0, "output_tokens": 0,
                                      "cache_read_tokens": 0, "cache_creation_tokens": 0, "runs": 0})
            e["runs"] += 1
            e["cost"] += u.get("cost_usd") or 0
            for f in ("input_tokens", "output_tokens", "cache_read_tokens", "cache_creation_tokens"):
                e[f] += u.get(f) or 0
    return {"days": [by_day[k] for k in sorted(by_day)], "cycles": sorted(cycles, key=lambda c: c["done_at"]), "cycles_unplotted": unplotted,
            "issue_cost": sorted(issue_cost.values(), key=lambda e: -e["cost"]), "models": sorted(models.values(), key=lambda e: -e["cost"])}


def build_flow(setup, q):
    """/api/flow?from=YYYY-MM-DD&to=YYYY-MM-DD (local days, inclusive; default the last 30). Reads the cached history only."""
    now = float(os.environ.get("FACTORY_DASHBOARD_NOW") or time.time())
    today = datetime.fromtimestamp(now).strftime("%Y-%m-%d")
    try:
        end = flow.day_start(q.get("to") or today) + 86400
        start = flow.day_start(q["from"]) if q.get("from") else end - 30 * 86400
    except ValueError:
        return {"error": "from and to must be dates like 2026-01-31"}
    if start >= end:
        return {"error": "the range is empty: from is after to"}
    hist = read_json(os.path.join(setup.state_dir, "board-history.json"))
    brd = board(setup)
    out = flow.build_flow(setup.statuses, setup.labels, brd["issues"], hist if isinstance(hist, dict) else {},
                          read_jsonl(os.path.join(setup.state_dir, "runs.jsonl")), start, end, now)
    out["history_missing"] = not isinstance(hist, dict)
    out["board_as_of"] = brd["as_of"]
    for sect in (out["lead"]["points"], out["cycle"]["points"]):
        for p in sect:
            p["url"] = p["url"] or setup.issue_url(p["key"])
    return out


def project_info(s, view):
    """What the page needs to know about a project to link and label its rows."""
    return {"name": s.name, "slug": s.slug, "team_key": s.team_key, "workspace_url": s.workspace_url,
            "github": s.github, "statuses": s.statuses, "tick_seconds": s.tick_seconds, "size_caps": s.sizes,
            "state_dir": s.state_dir, "log_dir": s.log_dir, "shared_log_dir": s.shared_log_dir,
            "global_dir": s.global_dir, "state_missing": not os.path.isdir(s.state_dir),
            "config_problem": "; ".join(s.problems) or None, "config_exists": os.path.isfile(s.config_path),
            "board_url": (s.workspace_url + "/team/%s/active" % s.team_key) if s.workspace_url and s.team_key else None}


def latest_rate_limit(view, setups, logs_by=None):
    """The newest rate-limit event in any run log of these projects, with the log's name, or None."""
    latest = None
    for s in setups:
        logs = logs_by[s.slug] if logs_by else run_logs(s)
        for base in sorted(logs, reverse=True):
            info = scan_run_log(safe_log_path(view, setups, logs[base]) or "")
            if info and info.get("rate_limit"):
                if latest is None or (info["updated_at"] > latest["updated_at"]):
                    latest = dict(info["rate_limit"], log=logs[base], updated_at=info["updated_at"])
                break
    return latest


def build_status(view, sel):
    setups = view.select(sel)
    runs, issues, boards, logs_by = [], [], {}, {}
    for s in setups:
        logs = run_logs(s)
        logs_by[s.slug] = logs
        for r in read_jsonl(os.path.join(s.state_dir, "runs.jsonl")):
            r["log"] = logs.get("run-%s.log" % r.get("run_id"))
            r["day"] = day(r.get("started_at") or r.get("ended_at"))
            r["project"] = s.slug
            runs.append(r)
        boards[s.slug] = board(s)
        issues += boards[s.slug]["issues"]
    runs.sort(key=lambda r: r.get("started_at") or r.get("ended_at") or "")
    gate = gate_events(view, setups)
    states, done_count = {}, 0
    queue, waiting, problems = [], [], []
    for s in setups:
        st = s.statuses
        closed = {st["done"], "Canceled", "Duplicate"}
        needs_human = s.labels.get("needs_human", "needs-human")
        for i in boards[s.slug]["issues"]:
            states[i["state"]] = states.get(i["state"], 0) + 1
            done_count += i["state"] == st["done"]
            if i["state"] == st["ready_to_implement"]:
                queue.append(i)
            if i["state"] in (st["in_progress"], st["in_review"], st["ready"]):
                waiting.append(i)
            if i["state"] not in closed and (i["state"] == st["needs_action"] or needs_human in i["labels"]):
                problems.append(i)
    # The queue reads in the order the gate visits the projects, so the first group is the one that runs next.
    rotation = view.rotation()
    queue.sort(key=lambda i: rotation.index(i["project"]))
    next_project = queue[0]["project"] if queue else None
    as_of = [b["as_of"] for b in boards.values() if b["as_of"]]
    return {
        "mode": view.mode, "projects": [project_info(s, view) for s in view.setups], "selected": setups[0].slug if len(setups) == 1 and sel not in (None, "", "all") else "all",
        "registry_problems": view.registry_problems,
        "problems": [{"project": s.slug, "name": s.name, "text": t} for s in setups for t in s.problems]
                    + [{"project": s.slug, "name": s.name, "text": "no state directory at %s" % s.state_dir} for s in setups if not os.path.isdir(s.state_dir)],
        "live": live_state(view, setups),
        "board": {"as_of": min(as_of) if as_of else None, "missing": all(b["missing"] for b in boards.values()), "states": states, "done": done_count,
                  "queue": queue, "in_flight": waiting, "attention": problems, "next_project": next_project, "cursor": view.next_cursor()},
        "runs": runs[-200:], "gate": [g for g in gate if g["sev"] != "info" or g["kind"] == "sleep"][-400:],
        "series": build_series(setups, runs, gate, issues), "rate_limit": latest_rate_limit(view, setups, logs_by),
    }


# ---------------------------------------------------------------- logs

RUN_FILE_RE = re.compile(r"^run-\d{8}-\d{6}-([a-z0-9-]+)$", re.I)


def ours(slugs, prefix, name):
    """In the shared log dir, run files carry the project's slug; other projects' are not listed or served."""
    top = name.split("/")[0]
    if prefix != SHARED or not top.lower().startswith("run-"):
        return True
    m = RUN_FILE_RE.match(top.split(".")[0])
    return bool(m) and m.group(1).lower() in slugs


def log_roots(setups):
    """{prefix: directory} of the log dirs of these projects; a dir shared by several is listed once."""
    out = {}
    for s in setups:
        for prefix, root in s.log_roots():
            out.setdefault(prefix, root)
    return out


def list_logs(setups):
    """Every file under the log dirs (run procedures are nested), newest names first. Symlinks are skipped."""
    out, slugs = [], {s.slug for s in setups}
    for prefix, root in log_roots(setups).items():
        for where, dirs, files in os.walk(root):
            rel = os.path.relpath(where, root)
            dirs[:] = [d for d in dirs if rel.count(os.sep) < 2]
            for name in files:
                n = name if rel == "." else "%s/%s" % (rel.replace(os.sep, "/"), name)
                p = os.path.join(where, name)
                if os.path.islink(p) or not LOG_NAME_RE.match(n) or not ours(slugs, prefix, n):
                    continue
                try:
                    st = os.stat(p)
                except OSError:
                    continue
                out.append({"name": "%s/%s" % (prefix, n) if prefix else n, "size": st.st_size,
                            "mtime": epoch_to_iso(st.st_mtime)})
    return sorted(out, key=lambda e: e["name"], reverse=True)


def run_logs(setup):
    """{file name: served name} of this project's run logs in every log dir."""
    out = {}
    for prefix, root in setup.log_roots():
        for name in os.listdir(root) if os.path.isdir(root) else []:
            if name.startswith("run-") and name.endswith(".log") and ours({setup.slug}, prefix, name):
                out[name] = "%s/%s" % (prefix, name) if prefix else name
    return out


def log_name(setup, path):
    """The served name of a log file given by its real path, or None if it is outside the log dirs."""
    real = os.path.realpath(path)
    for prefix, root in setup.log_roots():
        base = os.path.realpath(root) + os.sep
        if real.startswith(base):
            n = real[len(base):].replace(os.sep, "/")
            return "%s/%s" % (prefix, n) if prefix else n
    return None


def resolve_log(setups, name):
    """(real path, prefix, rest) of a served log name, or None when it is not a file of these projects' log dirs."""
    if not name or not LOG_NAME_RE.match(name) or {".", ".."} & set(name.split("/")):
        return None
    roots = log_roots(setups)
    prefix, rest = "", name
    for pf in sorted((p for p in roots if p), key=len, reverse=True):
        if name.startswith(pf + "/"):
            prefix, rest = pf, name[len(pf) + 1:]
            break
    if prefix not in roots or not ours({s.slug for s in setups}, prefix, rest):
        return None
    root = os.path.realpath(roots[prefix])
    p = os.path.realpath(os.path.join(root, rest))
    return (p, prefix, rest) if p.startswith(root + os.sep) and os.path.isfile(p) else None


def safe_log_path(view, setups, name):
    r = resolve_log(setups, name)
    return r[0] if r else None


def read_tail(path, tail_lines, grep, pretty, only_slug=None):
    """The last lines of a file. `only_slug` keeps a shared gate.log to one project's lines and the Mac's own."""
    try:
        size = os.path.getsize(path)
        with open(path, "rb") as f:
            f.seek(max(0, size - SIZE_CAP_BYTES))
            text = f.read().decode("utf-8", errors="replace")
    except OSError:
        return ""
    if size > SIZE_CAP_BYTES:
        text = text.split("\n", 1)[-1]
    return shape(text, tail_lines, grep, pretty, only_slug)


def only_slug_for(view, setups, prefix, rest):
    """The shared gate.log holds every project's lines: a chosen project sees its own and the Mac's."""
    return setups[0].slug if prefix == SHARED and rest == "gate.log" and len(setups) == 1 and view.mode == "registry" else None


def is_run_log(path):
    return os.path.basename(path).startswith("run-") and path.endswith(".log")


def shape(text, tail_lines, grep, pretty, only_slug=None):
    """Log text -> the last tail_lines lines, readable when pretty, of one project when only_slug, only those containing grep."""
    if pretty:
        text = pretty_run_log(text)
    lines = text.splitlines()
    if only_slug:
        def mine(l):
            m = LINE_RE.match(l)
            return bool(m) and (m.group(2) in (None, only_slug) or m.group(3).startswith("sleep gap"))
        lines = [l for l in lines if mine(l)]
    if grep:
        rx = re.compile(re.escape(grep), re.I)
        lines = [l for l in lines if rx.search(l)]
    return "\n".join(lines[-tail_lines:])


# ---------------------------------------------------------------- config view

GATE_SCRIPT_RE = re.compile(r"/(factory|watcher)-gate\.sh$")


def launchctl_loaded(label):
    """True/False from `launchctl list <label>` (read-only); None when launchctl cannot be run."""
    try:
        return subprocess.run([os.environ.get("FACTORY_DASHBOARD_LAUNCHCTL") or "launchctl", "list", label],
                              capture_output=True, timeout=5).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return None


def gate_jobs(view):
    """The gate jobs installed in ~/Library/LaunchAgents (a plist that runs factory-gate.sh or watcher-gate.sh), each with
    whether launchd has it loaded and which projects it serves: those its registry lists, or, with no registry, the one
    whose repository it was installed for."""
    la = expand(os.environ.get("FACTORY_DASHBOARD_LAUNCH_AGENTS") or "~/Library/LaunchAgents")
    out = []
    for path in sorted(glob.glob(os.path.join(la, "*.plist"))):
        try:
            with open(path, "rb") as f:
                d = plistlib.load(f)
        except (OSError, ValueError, plistlib.InvalidFileException):
            continue
        if not isinstance(d, dict):
            continue
        script = next((a for a in d.get("ProgramArguments") or [] if isinstance(a, str) and GATE_SCRIPT_RE.search(a)), None)
        if not script:
            continue
        gdir = os.path.dirname(script)
        serves, has_registry = [], os.path.isfile(os.path.join(gdir, "projects.yaml"))
        if has_registry:
            reg = load_config(os.path.join(gdir, "projects.yaml"))[0]
            serves = [e["slug"] for e in reg.get("projects") or [] if isinstance(e, dict) and isinstance(e.get("slug"), str)]
        else:
            env = d.get("EnvironmentVariables") if isinstance(d.get("EnvironmentVariables"), dict) else {}
            repo = canon(read_text(os.path.join(gdir, "factory-repo")) or env.get("FACTORY_REPO") or "")
            serves = [s.slug for s in view.setups if repo and (canon(s.repo) == repo)]
        label = d.get("Label") if isinstance(d.get("Label"), str) else os.path.basename(path)[:-len(".plist")]
        out.append({"label": label, "plist": path, "script": script, "dir": gdir, "registry": has_registry,
                    "interval_seconds": d.get("StartInterval") if isinstance(d.get("StartInterval"), int) else None,
                    "loaded": launchctl_loaded(label), "serves": serves})
    return out


def folder(path):
    return {"path": path, "exists": os.path.isdir(path)} if path else None


# The Config tab's tabs and the keys on each, in the order shown. A fixed list, extended key by key: only these keys are
# ever copied from a config, so a secret that got into a file cannot show. scripts/test-factory-dashboard.sh fails when
# a key the loader (scripts/factory-config.sh) knows is missing here.
CONFIG_TABS = [("key", "Key settings"), ("models", "Models"), ("tracker", "Tracker"), ("work", "Work and limits"),
               ("automation", "Automation"), ("commands", "Commands and CI"), ("review", "Board and review"), ("paths", "Paths and jobs")]
CONFIG_KEYS = {
    "tracker": """tracker.kind tracker.api_url tracker.workspace_name tracker.workspace_url tracker.team_key
        tracker.key_keychain_service tracker.app_keychain_service tracker.app_name tracker.bot_prefix tracker.claim_text tracker.projects
        tracker.statuses.spec tracker.statuses.ready_to_implement tracker.statuses.in_progress tracker.statuses.in_review
        tracker.statuses.ready tracker.statuses.needs_action tracker.statuses.done
        tracker.labels.watcher tracker.labels.queued tracker.labels.needs_human tracker.labels.agent_question
        tracker.labels.parallel_safe tracker.labels.agent_prefix tracker.labels.agent_roles tracker.labels.area_group
        tracker.labels.size_group tracker.labels.auto_pickup tracker.labels.no_auto_pickup tracker.labels.auto_merge
        tracker.labels.no_auto_merge people.owner.name people.owner.short_name""",
    "work": """areas sizes.caps_minutes sizes.default_cap_minutes sizes.max_run_cap_minutes
        limits.tick_seconds limits.max_issues_per_run limits.stale_claim_seconds limits.relaunch_same_seconds
        limits.idle_kill_seconds limits.kill_grace_seconds limits.upkeep_cap_minutes limits.new_lock_grace_seconds
        limits.orphan_grace_seconds limits.backoff_default_seconds limits.backoff_max_reset_seconds limits.usage_limit_pattern
        limits.max_finish_attempts limits.max_upkeep_attempts limits.max_upkeep_prs limits.write_error_log_seconds
        limits.park_max_attempts limits.park_pause_seconds limits.state_file_max_records limits.gate_log_max_lines
        limits.gate_log_keep_lines limits.run_log_retention_days limits.run_log_keep_count limits.build_minutes
        limits.review_fix_minutes limits.review_rounds limits.ci_wait_minutes limits.tracker_read_timeout_seconds
        limits.tracker_write_timeout_seconds limits.git_net_low_speed_seconds limits.tracker_page_size
        limits.net_call_timeout_seconds limits.sleep_gap_seconds limits.keep_awake_during_run""",
    "automation": """automation.pickup.enabled automation.pickup.sizes automation.pickup.require_sections
        automation.pickup.quiet_minutes automation.pickup.max_per_day automation.merge.enabled automation.merge.sizes
        automation.merge.wait_minutes automation.merge.max_changed_lines automation.merge.protected_paths automation.merge.skip_patterns automation.merge.method""",
    "commands": """commands.env commands.install commands.packages commands.dev.cmd commands.dev.port commands.dev.parallel_ports
        commands.formatters workspace.root workspace.hooks.after_create workspace.hooks.before_run workspace.hooks.after_run
        workspace.hooks.before_remove ci.required_check ci.ready_red_conclusions ci.upkeep_failed_conclusions""",
    "review": """board.interval_seconds board.done_days board.stale_gate_seconds
        notify.enabled notify.title notify.command ui_review.enabled ui_review.max_screenshots ui_review.max_image_width
        ui_review.max_findings ui_review.design_docs ui_review.blocking""",
    "paths": """project.name project.slug project.repo_path project.github project.default_branch project.branch_prefix
        project.rules_file project.context_docs project.pr_template project.issue_template
        paths.state_dir paths.log_dir paths.claude_bin paths.launchd_prefix paths.launchd_path
        dashboard.enabled dashboard.port dashboard.tailscale_host dashboard.tailscale_login prompts.dir prompts.sweep prompts.finish prompts.upkeep""",
}
# Key settings: (key, plain name, bold). A key that is also on its own tab shows in both; "models.<role>" is a model row.
KEY_SETTINGS = [
    ("automation.merge.enabled", "Auto-merge", True), ("automation.pickup.enabled", "Auto-pickup", True),
    ("automation.merge.max_changed_lines", "Auto-merge size limit (changed lines)", False),
    ("automation.pickup.max_per_day", "Auto-pickup size limit (picks per day)", False),
    ("limits.max_issues_per_run", "Most issues in one run", False),
    ("models.orchestrator", "Orchestrator model", False), ("models.implementer", "Implementer model", False),
    ("notify.enabled", "Notifications", False),
]


# Each key's default, as the loader (scripts/factory-config.sh) fills it; a string may use <slug>, <name> and <owner>. A key
# with no default (optional, left unset) is not here. scripts/test-factory-dashboard.sh compares this with the loader's table.
CONFIG_DEFAULTS = {
    "project.default_branch": "main",
    "project.rules_file": "CLAUDE.md",
    "project.context_docs": [],
    "project.pr_template": ".github/pull_request_template.md",
    "project.issue_template": "docs/issue-template.md",
    "tracker.kind": "linear",
    "tracker.api_url": "https://api.linear.app/graphql",
    "tracker.workspace_name": "<name>",
    "tracker.key_keychain_service": "<slug>-linear",
    "tracker.app_keychain_service": "<slug>-linear-app",
    "tracker.app_name": "<name> Factory",
    "tracker.bot_prefix": "🤖",
    "tracker.claim_text": "Claimed",
    "tracker.projects": [],
    "tracker.statuses.spec": "Spec",
    "tracker.statuses.ready_to_implement": "Ready to implement",
    "tracker.statuses.in_progress": "In Progress",
    "tracker.statuses.in_review": "In Review",
    "tracker.statuses.ready": "Ready",
    "tracker.statuses.needs_action": "Needs action",
    "tracker.statuses.done": "Done",
    "tracker.labels.watcher": "watcher",
    "tracker.labels.queued": "queued",
    "tracker.labels.needs_human": "needs-human",
    "tracker.labels.agent_question": "agent-question",
    "tracker.labels.parallel_safe": "parallel-safe",
    "tracker.labels.agent_prefix": "agent:",
    "tracker.labels.agent_roles": ["implementer", "reviewer", "verifier", "upkeep"],
    "tracker.labels.area_group": "area",
    "tracker.labels.size_group": "size",
    "tracker.labels.auto_pickup": "auto-pickup",
    "tracker.labels.no_auto_pickup": "no-auto-pickup",
    "tracker.labels.auto_merge": "auto-merge",
    "tracker.labels.no_auto_merge": "no-auto-merge",
    "people.owner.short_name": "<owner>",
    "workspace.root": ".claude/worktrees",
    "commands.install": [],
    "areas": [],
    "sizes.default_cap_minutes": 150,
    "sizes.max_run_cap_minutes": 240,
    "limits.tick_seconds": 120,
    "limits.max_issues_per_run": 3,
    "limits.stale_claim_seconds": 10800,
    "limits.relaunch_same_seconds": 3600,
    "limits.idle_kill_seconds": 1200,
    "limits.kill_grace_seconds": 5,
    "limits.upkeep_cap_minutes": 150,
    "limits.new_lock_grace_seconds": 600,
    "limits.orphan_grace_seconds": 600,
    "limits.backoff_default_seconds": 1800,
    "limits.backoff_max_reset_seconds": 21600,
    "limits.usage_limit_pattern": "spend limit|usage limit|rate limit",
    "limits.max_finish_attempts": 2,
    "limits.max_upkeep_attempts": 2,
    "limits.max_upkeep_prs": 3,
    "limits.write_error_log_seconds": 3600,
    "limits.park_max_attempts": 3,
    "limits.park_pause_seconds": 3600,
    "limits.state_file_max_records": 200,
    "limits.gate_log_max_lines": 4000,
    "limits.gate_log_keep_lines": 2000,
    "limits.run_log_retention_days": 14,
    "limits.run_log_keep_count": 50,
    "limits.build_minutes": 60,
    "limits.review_fix_minutes": 45,
    "limits.review_rounds": 2,
    "limits.ci_wait_minutes": 10,
    "limits.tracker_read_timeout_seconds": 20,
    "limits.tracker_write_timeout_seconds": 30,
    "limits.git_net_low_speed_seconds": 30,
    "limits.tracker_page_size": 50,
    "limits.net_call_timeout_seconds": 30,
    "limits.sleep_gap_seconds": 600,
    "limits.keep_awake_during_run": True,
    "ci.required_check": "CI OK",
    "ci.ready_red_conclusions": ["FAILURE", "TIMED_OUT", "CANCELLED", "STARTUP_FAILURE", "ACTION_REQUIRED"],
    "ci.upkeep_failed_conclusions": ["FAILURE", "TIMED_OUT", "STARTUP_FAILURE"],
    "automation.pickup.enabled": False,
    "automation.pickup.sizes": ["S", "M"],
    "automation.pickup.require_sections": ["Spec", "Acceptance criteria"],
    "automation.pickup.quiet_minutes": 30,
    "automation.pickup.max_per_day": 3,
    "automation.merge.enabled": False,
    "automation.merge.sizes": ["S", "M"],
    "automation.merge.wait_minutes": 30,
    "automation.merge.max_changed_lines": 400,
    "automation.merge.protected_paths": [],
    "automation.merge.skip_patterns": [],
    "automation.merge.method": "squash",
    "paths.state_dir": "~/Library/Application Support/<slug>",
    "paths.log_dir": "~/Library/Logs/<slug>-watcher",
    "paths.claude_bin": "~/.local/bin/claude",
    "paths.launchd_prefix": "com.<slug>",
    "paths.launchd_path": "~/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
    "board.interval_seconds": 60,
    "board.done_days": 7,
    "board.stale_gate_seconds": 300,
    "dashboard.enabled": True,
    "dashboard.port": 27272,
    "notify.enabled": True,
    "notify.title": "<name> watcher",
    "ui_review.enabled": False,
    "ui_review.max_screenshots": 4,
    "ui_review.max_image_width": 1280,
    "ui_review.max_findings": 6,
    "ui_review.design_docs": [],
    "ui_review.blocking": False,
    "prompts.dir": "factory/prompts",
    "prompts.sweep": "sweep-task.md",
    "prompts.finish": "finish-task.md",
    "prompts.upkeep": "upkeep-task.md",
}


def default_of(key, slug, name, owner):
    v = CONFIG_DEFAULTS.get(key)
    if isinstance(v, str):
        v = v.replace("<slug>", slug or "").replace("<name>", name or "").replace("<owner>", (owner or "").split(" ")[0])
    return v


def default_for(setup, key):
    if key == "sizes.caps_minutes":
        return {"S": 45, "M": 90, "L": 150}
    return default_of(key, setup.slug, setup.name, dig(setup.cfg, "people.owner.name", ""))


def plain_name(key):
    parts = key.split(".")
    if parts[0] in ("limits", "project", "board", "dashboard", "prompts", "paths", "notify", "ci", "commands") or len(parts) == 1:
        parts = parts[1:] or parts  # the tab already says which group
    elif parts[0] == "sizes":
        parts = parts[1:]
    elif parts[-2] in ("pickup", "merge"):
        parts = [parts[-2]] + parts[-1:]
    else:
        parts = parts[-2:]
    return " ".join(parts).replace("_", " ").capitalize()


def option_value(v):
    """Scalars, and lists or maps of scalars, as they are; anything deeper as compact JSON text."""
    flat = (type(None), bool, int, float, str)
    if isinstance(v, flat) or (isinstance(v, list) and all(isinstance(x, flat) for x in v)) \
            or (isinstance(v, dict) and all(isinstance(x, flat) for x in v.values())):
        return v
    return json.dumps(v, ensure_ascii=False, separators=(",", ":"))


def models_of(state_dir):
    """The model for each role, and the size overrides, from the config the gate last validated (models-last-good.json)."""
    m = read_json(os.path.join(state_dir, "models-last-good.json"))
    roles = m.get("roles") if isinstance(m, dict) and isinstance(m.get("roles"), dict) else {}
    by_size = m.get("by_size") if isinstance(m, dict) and isinstance(m.get("by_size"), dict) else {}
    pick = lambda e: {k: e.get(k) for k in ("model", "profile", "effort") if e.get(k) is not None}
    return ({r: pick(e) for r, e in roles.items() if isinstance(e, dict)},
            [dict(size=z, role=r, **pick(e)) for z, d in by_size.items() if isinstance(d, dict)
             for r, e in d.items() if isinstance(e, dict)])


def config_options(s, shown, models, size_overrides, edit=None):
    """Every option on its own row: tab, key, plain name, value, whether the file sets it or it is a default, and (edit) how
    the page may change it. edit(key, value) gives that last part."""
    def row(tab, key, name, value, source, bold=False):
        parts = key.split(".")
        if parts[0] == "models" and len(parts) in (2, 3) and parts[-1] != "effort":  # a role's model, from the key tab or the models tab
            ed_key = "models.roles.%s.model" % parts[-1]
        else:
            ed_key = key
        if key.startswith("models.by_size."):
            e = {"mode": "readonly", "reason": "A size override: edit models.local.yaml by hand."}
        else:
            e = (edit(ed_key, value) if edit else None) or {"mode": "readonly", "reason": "Not editable here."}
        return {"tab": tab, "key": key, "name": name, "value": value, "source": source, "bold": bold, "edit": e}

    owner = dig(shown, "people.owner.name", "")

    def of(key):
        if dig(s.disk_cfg, key) is not None:
            return option_value(dig(shown, key)), "file"
        v = dig(shown, key)
        return option_value(v if v is not None else default_of(key, s.slug, s.name, owner)), "default"

    def model_text(m):
        return None if not m else m.get("model", "") + (" (%s)" % m["effort"] if m.get("effort") else "")
    out = []
    for key, name, bold in KEY_SETTINGS:
        if key.startswith("models."):
            out.append(row("key", key, name, model_text(models.get(key[7:])), "models", bold))
        else:
            out.append(row("key", key, name, *of(key), bold))
    for r, m in models.items():
        out.append(row("models", "models.roles.%s" % r, r.replace("_", " ").capitalize(), model_text(m), "models"))
        if r == "orchestrator":
            out.append(row("models", "models.roles.orchestrator.effort", "Orchestrator effort", (m or {}).get("effort"), "models"))
    for o in size_overrides:
        out.append(row("models", "models.by_size.%s.%s" % (o["size"], o["role"]), "Size %s, %s" % (o["size"], o["role"].replace("_", " ")),
                       model_text(o), "models"))
    for tab, keys in CONFIG_KEYS.items():
        out += [row(tab, k, plain_name(k), *of(k)) for k in keys.split()]
    order = {t: i for i, (t, _) in enumerate(CONFIG_TABS)}
    return sorted(out, key=lambda r: order[r["tab"]])  # stable: a tab keeps the order above


def project_config(s, jobs, editor, engine, global_dir):
    """One project for the config view. A fixed list of fields: nothing else of the config is copied, so a secret that
    got into a file cannot show here, and the Keychain is never read (only the names of its items are shown)."""
    gate = s.gate_cfg
    shown = gate if gate else s.cfg
    disk_ok = os.path.isfile(s.config_path) and not s.problem
    diff = config_diff(s.disk_cfg, gate) if gate and disk_ok else []
    cfg_file = {"file": s.config_path, "read_from": s.config_origin, "file_exists": os.path.isfile(s.config_path),
                "file_problem": s.problem, "shown": "the config the gate last read" if gate else "the file on disk (the gate has not read it yet)",
                "gate_read_at": None, "differs": bool(diff) or bool(gate and not disk_ok), "differing_keys": diff}
    for name in ("config.json", "config.lastgood.json"):
        try:
            cfg_file["gate_read_at"] = epoch_to_iso(os.stat(os.path.join(s.state_dir, name)).st_mtime)
            break
        except OSError:
            continue
    prefix = dig(shown, "paths.launchd_prefix") or "com.%s" % s.slug
    ljobs = [{"label": "%s.board-sync" % prefix, "role": "board sync", "loaded": launchctl_loaded("%s.board-sync" % prefix)}]
    repo = s.repo or expand(dig(shown, "project.repo_path", ""))
    models, size_overrides = models_of(s.state_dir)
    ctx = editor.context(s, engine, global_dir)
    if not models and ctx["default"]:  # the gate has not validated a models config yet: show what it will read
        models = {r: {k: e[k] for k in ("model", "effort") if e.get(k)} for r, e in configedit.merged_models(ctx["default"], ctx["local"])["roles"].items()}
    return {
        "name": s.name, "slug": s.slug, "repo": folder(repo), "github": s.github,
        "tracker": {"kind": dig(shown, "tracker.kind", "linear"), "workspace_name": dig(shown, "tracker.workspace_name"),
                    "workspace_url": s.workspace_url, "team_key": s.team_key,
                    "keychain_items": {"api_key": dig(shown, "tracker.key_keychain_service") or "%s-linear" % s.slug,
                                       "app_key": dig(shown, "tracker.app_keychain_service") or "%s-linear-app" % s.slug}},
        "config": cfg_file,
        "folders": {"state": folder(s.state_dir), "log": folder(s.log_dir), "shared_log": folder(s.shared_log_dir)},
        "launchd": {"prefix": prefix, "jobs": ljobs, "gates": [j["label"] for j in jobs if s.slug in j["serves"]]},
        "tabs": [{"id": t, "name": n} for t, n in CONFIG_TABS],
        "options": config_options(s, shown, models, size_overrides, lambda k, v: editor.describe(ctx, k, v)),
        "edit": editor.summary(ctx),
        "problems": s.problems,
    }


def build_config(view, port, editor, remote=False):
    jobs = gate_jobs(view)
    engine = Doctor.engine_dir(view)
    live = live_state(view, view.setups)
    held = [{"project": r["project"], "name": r["name"], "started_at": r["started_at"], "kind": r["kind"], "pid": r["pid"], "alive": r["alive"]}
            for r in live["runs"]]
    if live["other"]:
        held.append({"project": live["other"]["project"], "name": None, "started_at": live["other"]["started_at"]})
    st = live["status"] or {}
    interval = next((j["interval_seconds"] for j in jobs if j["interval_seconds"]), None)
    projects = [project_config(s, jobs, editor, engine, view.global_dir) for s in view.setups]
    if remote:  # BUL-61: a phone sees the config, and the page says why it cannot change it (the server refuses a save too)
        for p in projects:
            for part in ("factory", "models"):
                p["edit"][part].update(editable=False, reason=REMOTE_READ_ONLY)
            p["edit"].update(unlocked=False, unlocked_seconds=0)
            for o in p["options"]:
                o["edit"] = {"mode": "readonly", "reason": REMOTE_READ_ONLY}
    warnings = []
    for s in view.setups:
        mine = [j["label"] for j in jobs if s.slug in j["serves"]]
        if len(mine) > 1:
            warnings.append({"kind": "several-gates", "project": s.slug,
                             "text": "%s is served by %d gate jobs (%s). A Mac has one gate; each job has its own run lock, so two runs can be live at once." % (s.name, len(mine), ", ".join(mine))})
    for p in projects:
        for what, f in (("repository folder", p["repo"]), ("state folder", p["folders"]["state"]), ("log folder", p["folders"]["log"])):
            if f and not f["exists"]:
                warnings.append({"kind": "missing-folder", "project": p["slug"], "text": "%s: the %s %s does not exist." % (p["name"], what, f["path"])})
        if not p["config"]["file_exists"]:
            warnings.append({"kind": "missing-folder", "project": p["slug"], "text": "%s: the config file %s does not exist." % (p["name"], p["config"]["file"])})
    if view.shared_log_dir and not os.path.isdir(view.shared_log_dir):
        warnings.append({"kind": "missing-folder", "project": None, "text": "The shared log folder %s does not exist." % view.shared_log_dir})
    by_state = {}
    for s in view.setups:
        by_state.setdefault(canon(s.state_dir), []).append(s.name)
    for path, names in by_state.items():
        if len(names) > 1:
            warnings.append({"kind": "shared-state-dir", "project": None, "text": "%s share the state folder %s; their runs, board cache and locks would mix." % (" and ".join(names), path)})
    return {
        "factory": {"mode": view.mode, "project_count": len(view.setups), "factory_dir": view.global_dir,
                    "registry_file": view.registry_path if view.mode == "registry" else None, "registry_problems": view.registry_problems,
                    "shared_log_dir": view.shared_log_dir, "gate_jobs": jobs,
                    "tick_seconds": interval or view.tick_seconds, "run_lock": {"held": bool(held), "runs": held},
                    "backoff": {"active": st.get("state") == "backoff", "until": st.get("backoff_until")},
                    "next_project": view.next_cursor() if view.mode == "registry" else None,
                    "dashboard_address": "http://127.0.0.1:%d/" % port},
        "projects": projects, "warnings": warnings,
        "remote": {"read_only": True, "why": REMOTE_READ_ONLY} if remote else None,
    }


# ---------------------------------------------------------------- the doctor (the one thing the page can start)

DOCTOR_RELATIVE = os.path.join("scripts", "factory-doctor.sh")  # inside the engine clone; the command is fixed
# FACTORY_DASHBOARD_DOCTOR replaces the script in tests
DOCTOR_SECONDS = 120.0  # a run is stopped after this long (FACTORY_DASHBOARD_DOCTOR_SECONDS shortens it in tests)
DOCTOR_LINES = 400  # lines kept for a page that opens later
DOCTOR_LINE_CHARS = 4000  # a fix line can carry several commands and long paths; a cut one is unusable
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
SECRET_RES = [
    re.compile(r"\b(?:lin_api_|lin_oauth_|ghp_|gho_|ghs_|ghu_|github_pat_|sk-ant-|sk-|xox[a-z]-)[A-Za-z0-9_\-]{8,}"),
    re.compile(r"(?i)\b(bearer|token|secret|password|passwd|api[_-]?key|authorization)\b(\s*[:=]\s*|\s+)[^\s\"',;]{6,}"),
    re.compile(r"\b[A-Za-z0-9+_\-]{40,}\b"),
]


def redact(text):
    """What the page shows never carries a secret: known token shapes, name=value pairs and long opaque strings."""
    text = ANSI_RE.sub("", text.replace("\r", ""))
    text = SECRET_RES[0].sub("[hidden]", text)
    text = SECRET_RES[1].sub(lambda m: m.group(1) + m.group(2) + "[hidden]", text)
    text = SECRET_RES[2].sub("[hidden]", text)
    return text[:DOCTOR_LINE_CHARS]


def doctor_level(text):
    """The doctor prints 'ok   <n> <name>: ...' or 'FAIL <n> <name>: ...' for each check."""
    if text.lstrip().startswith("fix ("):  # the fix that follows a failed check
        return "fix"
    return "ok" if text.startswith("ok ") else "fail" if text.startswith("FAIL") else ""


class Doctor:
    """At most one `factory doctor` run at a time, started only from the page's WebSocket. It streams each line to every
    open page, is stopped (with its child processes) after a time limit and when the server stops, and keeps the last
    result until the server restarts."""

    def __init__(self, factory, send_all):
        self.factory, self.send_all = factory, send_all
        self.token = secrets.token_urlsafe(24)  # put in the page by the server; a request without it is refused
        self.lock = threading.Lock()
        self.proc, self.stopped = None, None
        self.state = {"running": False, "project": None, "started_at": None, "lines": [], "result": None}
        self.seconds = float(os.environ.get("FACTORY_DASHBOARD_DOCTOR_SECONDS") or DOCTOR_SECONDS)

    def snapshot(self):
        with self.lock:
            return {"type": "doctor", "state": dict(self.state, lines=list(self.state["lines"]))}

    @staticmethod
    def engine_dir(view):
        """The engine clone, found as the gate finds it: FACTORY_ENGINE, the factory dir's factory-engine file, its
        factory-repo file, else the clone this script lives in (the dashboard started by hand from the clone). The
        installed dashboard lives in the factory dir, which has no doctor, so the doctor must run from the clone."""
        first = lambda text: text.splitlines()[0].strip() if text and text.strip() else ""
        for found in (os.environ.get("FACTORY_ENGINE"),
                      first(read_text(os.path.join(view.global_dir, "factory-engine"))),
                      first(read_text(os.path.join(view.global_dir, "factory-repo")))):
            if found and found.strip():
                return expand(found.strip())
        return os.path.dirname(HERE)

    def command(self, setup, view):
        script = os.environ.get("FACTORY_DASHBOARD_DOCTOR") or os.path.join(self.engine_dir(view), DOCTOR_RELATIVE)
        cmd = ["/bin/bash", script, "--config", setup.config_path]
        if view.mode == "registry":
            cmd += ["--project", setup.slug, "--factory-dir", view.global_dir]
        return cmd

    def request(self, msg):
        """Handle {"type":"doctor_run","token":...,"project":...}: None when a run started, else why it did not."""
        token = msg.get("token")
        if not isinstance(token, str) or not hmac.compare_digest(token.encode(), self.token.encode()):
            return "refused: missing or wrong token"
        project = msg.get("project")
        if not isinstance(project, str):
            return "refused: no project"
        view = self.factory.view()
        if project == "all":
            if len(view.setups) != 1:
                return "choose a project first"
            setup = view.setups[0]
        else:
            setup = view.by_slug.get(project[:100])
            if setup is None:
                return "refused: unknown project"
        with self.lock:
            if self.state["running"]:
                return "a doctor run is already in progress"
            cmd = self.command(setup, view)
            if not os.path.isfile(cmd[1]):  # say where it looked and how to fix it, on the page and as the result
                why = ("Could not run the doctor: %s does not exist. The dashboard looks for the Bullet Farm clone in "
                       "FACTORY_ENGINE, then the factory-engine file, then the factory-repo file in %s, then next to "
                       "the dashboard script. Put the clone's folder in %s (one line), or install the dashboard again "
                       "from the clone." % (cmd[1], view.global_dir, os.path.join(view.global_dir, "factory-engine")))
                now = time.time()
                self.state = {"running": False, "project": setup.slug, "started_at": now,
                              "lines": [{"text": why, "level": "fail"}],
                              "result": {"exit": None, "error": why, "seconds": 0, "finished_at": now, "stopped": None,
                                         "limit_seconds": self.seconds, "passed": 0, "failed": 0}}
                proc = None
            else:
                engine = self.engine_dir(view)
                try:
                    proc = subprocess.Popen(cmd, cwd=engine if os.path.isdir(engine) else None, stdin=subprocess.DEVNULL,
                                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True, bufsize=0)
                except OSError as e:
                    return "could not start the doctor: %s" % e.strerror
                self.proc, self.stopped = proc, None
                self.state = {"running": True, "project": setup.slug, "started_at": time.time(), "lines": [], "result": None}
        self.send_all(self.snapshot())
        if proc is None:
            return None
        threading.Thread(target=self.watch, args=(proc,), daemon=True).start()
        threading.Thread(target=self.read, args=(proc,), daemon=True).start()
        return None

    def read(self, proc):
        buf = b""
        while True:
            chunk = proc.stdout.read(4096)
            if not chunk:
                break
            buf += chunk
            *whole, buf = buf.split(b"\n")
            for raw in whole:
                self.line(raw)
            if len(buf) > 8 * DOCTOR_LINE_CHARS:  # a line that never ends
                self.line(buf)
                buf = b""
        if buf:
            self.line(buf)
        self.finish(proc)

    def line(self, raw):
        text = redact(raw.decode("utf-8", errors="replace").rstrip())
        entry = {"text": text, "level": doctor_level(text)}
        with self.lock:
            self.state["lines"] = (self.state["lines"] + [entry])[-DOCTOR_LINES:]
        self.send_all({"type": "doctor_line", "line": entry})

    def watch(self, proc):
        """Stops the run when it takes too long."""
        try:
            proc.wait(timeout=self.seconds)
        except subprocess.TimeoutExpired:
            self.stopped = "time"
            self.kill(proc)

    @staticmethod
    def kill(proc):
        """The doctor and everything it started: it runs in its own process group."""
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(proc.pid, sig)
            except (ProcessLookupError, PermissionError):
                return
            try:
                proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                continue
            break
        try:  # a child that ignored SIGTERM and outlived the leader
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass

    def finish(self, proc):
        code = proc.wait()
        with self.lock:
            lines, reason = self.state["lines"], self.stopped
            self.stopped = None
            self.state = dict(self.state, running=False, result={
                "exit": code, "seconds": round(time.time() - (self.state["started_at"] or time.time()), 1),
                "finished_at": time.time(), "stopped": reason, "limit_seconds": self.seconds,
                "passed": sum(1 for x in lines if x["level"] == "ok"), "failed": sum(1 for x in lines if x["level"] == "fail")})
            self.proc = None
        self.send_all(self.snapshot())

    def stop(self):
        """The server is stopping: take the run's processes with it."""
        proc = self.proc
        if proc is not None and proc.poll() is None:
            self.stopped = "server"
            self.kill(proc)


SETUP_SECONDS = 900.0  # a setup run (init, then the doctor) is stopped after this long
SETUP_LINES = 600
SETUP_LOCAL_ONLY = "Setup is only available at the factory Mac, not through the Tailscale address."


class SetupRun:
    """At most one setup run at a time (BUL-75): `factory init` for one project folder, then the doctor. It is started only
    from the page's WebSocket after the token, the loopback check and the owner's macOS confirmation, writes nothing itself
    (init does) and never commits or pushes in the project. Its output goes only to pages opened on this Mac."""

    def __init__(self, factory, send_local):
        self.factory, self.send_local = factory, send_local
        self.lock = threading.Lock()
        self.proc = None
        self.state = {"running": False, "folder": None, "step": None, "lines": [], "result": None}
        self.seconds = float(os.environ.get("FACTORY_DASHBOARD_SETUP_SECONDS") or SETUP_SECONDS)

    def snapshot(self):
        with self.lock:
            return {"type": "setup_run", "state": dict(self.state, lines=list(self.state["lines"]))}

    def start(self, repo, clean, engine):
        """None when a run started, else why not."""
        with self.lock:
            if self.state["running"]:
                return "A setup run is already in progress."
            self.state = {"running": True, "folder": repo, "step": "init", "lines": [], "result": None, "started_at": time.time()}
        threading.Thread(target=self.work, args=(repo, clean, engine), daemon=True).start()
        self.send_local(self.snapshot())
        return None

    def line(self, text, level=""):
        entry = {"text": redact(text), "level": level}
        with self.lock:
            self.state["lines"] = (self.state["lines"] + [entry])[-SETUP_LINES:]
        self.send_local({"type": "setup_line", "line": entry})

    def stream(self, cmd, cwd, env, doctor):
        """Runs one command, passing each output line on; its exit code, or None when it could not start."""
        try:
            proc = subprocess.Popen(cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    start_new_session=True, bufsize=0)
        except OSError as e:
            self.line("could not start %s: %s" % (cmd[1] if len(cmd) > 1 else cmd[0], e.strerror), "fail")
            return None
        self.proc = proc
        timer = threading.Timer(self.seconds, Doctor.kill, [proc])
        timer.daemon = True
        timer.start()
        buf = b""

        def emit(raw):
            text = raw.decode("utf-8", errors="replace").rstrip()
            self.line(text, doctor_level(redact(text)) if doctor else "")
        while True:
            chunk = proc.stdout.read(4096)
            if not chunk:
                break
            buf += chunk
            *whole, buf = buf.split(b"\n")
            for raw in whole:
                emit(raw)
            if len(buf) > 8 * DOCTOR_LINE_CHARS:
                emit(buf)
                buf = b""
        if buf:
            emit(buf)
        code = proc.wait()
        timer.cancel()
        self.proc = None
        return code

    def work(self, repo, clean, engine):
        env = dict(setupflow.tool_env(), FACTORY_SKIP_DASHBOARD_INSTALL="1")  # init must not restart this dashboard under itself
        result = {"folder": repo, "init_exit": None, "doctor_exit": None, "passed": 0, "failed": 0, "slug": None, "commit": []}
        try:
            self.line("$ factory init --project %s" % repo)
            cmd = setupflow.init_command(engine, repo, clean, from_tree=os.environ.get("FACTORY_DASHBOARD_SETUP_FROM_TREE") == "1")
            result["init_exit"] = self.stream(cmd, engine, env, False)
            if result["init_exit"] == 0:
                cfg, problem = load_config(setupflow.config_path(repo))
                slug = dig(cfg, "project.slug") if not problem else None
                result["slug"] = slug
                view = self.factory.view()
                setup = view.by_slug.get(slug) if slug else None
                with self.lock:
                    self.state["step"] = "doctor"
                self.send_local(self.snapshot())
                self.line("$ factory doctor")
                script = os.environ.get("FACTORY_DASHBOARD_DOCTOR") or os.path.join(engine, DOCTOR_RELATIVE)
                dcmd = ["/bin/bash", script, "--config", setupflow.config_path(repo)]
                if setup is not None and view.mode == "registry":
                    dcmd += ["--project", setup.slug, "--factory-dir", view.global_dir]
                result["doctor_exit"] = self.stream(dcmd, engine, env, True)
                with self.lock:
                    lines = list(self.state["lines"])
                result["passed"] = sum(1 for x in lines if x["level"] == "ok")
                result["failed"] = sum(1 for x in lines if x["level"] == "fail")
                result["commit"] = setupflow.uncommitted(repo)
        except Exception as e:  # say so on the page rather than leave it waiting
            print("factory-dashboard: setup run: %r" % (e,), file=sys.stderr)
            traceback.print_exc()
            self.line("The setup run failed (%s)." % type(e).__name__, "fail")
        with self.lock:
            self.state = dict(self.state, running=False, step=None, result=dict(result, finished_at=time.time()))
        self.send_local(self.snapshot())

    def stop(self):
        proc = self.proc
        if proc is not None and proc.poll() is None:
            Doctor.kill(proc)


# ---------------------------------------------------------------- watching files

WRITE_TIMEOUT = 5.0  # a tab that takes longer than this to accept one message is dropped
OUTBOX_MESSAGES = 200  # messages waiting for one tab; more than this and the tab is dropped
WATCH_SECONDS = 0.5  # how often the watcher looks at the files' stat; a change reaches the page within about this
PUSH_GAP = 1.0  # a kind of message goes out at most this often: a run log that streams does not flood the page
LOCK_FILES = ("info", "meta", "log", "cap", "slept")
STATE_FILES = ("runs.jsonl", "board-all.json", "board-history.json", "park-stuck", "config.json", "config.lastgood.json",
               "models-last-good.json", "models.local.yaml")


def stat_sig(path):
    try:
        st = os.stat(path)
    except (OSError, TypeError):
        return None
    return (st.st_mtime_ns, st.st_size, st.st_ino)


def live_signature(view):
    """What live_state() reads that changes while a run is live: the gates' status and tick files, the locks and their
    files, whether each run's process is alive, and the run's log."""
    parts = []
    for d in dict.fromkeys([view.global_dir] + [os.path.normpath(s.state_dir) for s in view.setups]):
        lock = os.path.join(d, "watcher.lock")
        parts += [stat_sig(os.path.join(d, "watcher-status.json")), stat_sig(os.path.join(d, "last-tick")), stat_sig(lock)]
        parts += [stat_sig(os.path.join(lock, n)) for n in LOCK_FILES]
        pid = (read_text(os.path.join(lock, "info")) or "").split("\t")[0]
        parts += [pid_alive(pid) if pid else None, stat_sig(read_text(os.path.join(lock, "log")))]
    return parts


def status_signature(view):
    """What build_status() and the config view read besides live state: the registry and configs, runs, the board cache,
    gate logs and the names of the log files (not the run logs' contents: a live run log is in live_signature)."""
    parts = [stat_sig(view.registry_path), stat_sig(os.path.join(view.global_dir, "next-project"))]
    roots = {}
    for s in view.setups:
        parts.append(stat_sig(s.config_path))
        parts += [stat_sig(os.path.join(s.state_dir, n)) for n in STATE_FILES]
        roots.update(dict.fromkeys([r for _, r in s.log_roots()]))
    for root in roots:
        parts.append(stat_sig(os.path.join(root, "gate.log")))
        try:
            parts.append(sorted(os.listdir(root)))
        except OSError:
            parts.append(None)
    return parts


def read_log_part(path, start, size):
    """Bytes [start, size) of a file, cut after the last newline: a line still being written waits for its end.
    Returns (text, offset to continue from)."""
    try:
        with open(path, "rb") as f:
            f.seek(start)
            data = f.read(max(0, size - start))
    except OSError:
        return "", start
    cut = data.rfind(b"\n") + 1
    return data[:cut].decode("utf-8", errors="replace"), start + cut


class Outbox:
    """What waits to be written to one connection, and since when it has been inside a write."""

    def __init__(self):
        self.q = queue.Queue(maxsize=OUTBOX_MESSAGES)
        self.sending_since = None

    def close(self):
        try:
            self.q.put_nowait(None)
        except queue.Full:  # the writer is behind: let it find the connection closed
            try:
                self.q.get_nowait()
                self.q.put_nowait(None)
            except (queue.Empty, queue.Full):
                pass


class Conn:
    """One open page: the project it looks at and the log it follows, if any."""

    def __init__(self, sel, remote=False):
        self.sel, self.follow, self.remote = sel, None, remote  # remote: it came in through tailscale serve (BUL-61)
        self.out = Outbox()


class Hub:
    """The open WebSockets, and the one thread that watches the files and pushes to them. A connection's own thread only
    reads what the page sends (select a project, follow / unfollow a log) and removes the connection when it closes."""

    def __init__(self, factory):
        self.factory = factory
        self.lock = threading.RLock()
        self.conns = {}  # websocket -> Conn
        self.stopped = threading.Event()
        self.view, self.view_sig = None, None
        self.doctor = Doctor(factory, self.send_all)
        self.setup = SetupRun(factory, self.send_local)

    def send_local(self, msg):
        """To the pages opened on this Mac only: a setup run's output never goes to a Tailscale page."""
        text = json.dumps(msg)
        with self.lock:
            targets = [ws for ws, c in self.conns.items() if not c.remote]
        for ws in targets:
            self.send(ws, text)

    def send_all(self, msg):
        text = json.dumps(msg)
        with self.lock:
            targets = list(self.conns)
        for ws in targets:
            self.send(ws, text)

    def add(self, ws, sel, remote=False):
        c = Conn(sel, remote)
        with self.lock:
            self.conns[ws] = c
        threading.Thread(target=self.write_loop, args=(ws, c.out), daemon=True).start()
        self.send(ws, self.doctor.snapshot())  # the last doctor result, or the run in progress

    def remove(self, ws):
        with self.lock:
            c = self.conns.pop(ws, None)
        if c:
            c.out.close()

    def count(self):
        with self.lock:
            return len(self.conns)

    def write_loop(self, ws, out):
        """The one thread that writes to a connection, so a slow tab holds up only itself."""
        while True:
            text = out.q.get()
            if text is None:
                return
            out.sending_since = time.monotonic()
            try:
                ws.send(text)
            except (ConnectionClosed, OSError):
                self.remove(ws)
                return
            finally:
                out.sending_since = None

    def send(self, ws, msg):
        """Queue a message; never blocks. A tab that has let a full queue build up is too slow: drop it."""
        text = msg if isinstance(msg, str) else json.dumps(msg)
        with self.lock:
            c = self.conns.get(ws)
        if c is None:
            return
        try:
            c.out.q.put_nowait(text)
        except queue.Full:
            self.drop(ws)

    def drop(self, ws):
        self.remove(ws)
        try:
            ws.socket.shutdown(socket.SHUT_RDWR)  # unblocks a write stuck on a full TCP buffer
        except OSError:
            pass

    def drop_stalled(self):
        now = time.monotonic()
        with self.lock:
            stuck = [ws for ws, c in self.conns.items() if c.out.sending_since and now - c.out.sending_since > WRITE_TIMEOUT]
        for ws in stuck:
            self.drop(ws)

    def current_view(self):
        """The factory as the files say now. Reading it runs yq for each config, so it is rebuilt only when the registry
        or a config file changed."""
        v = self.view
        if v is None or self.view_sig != self.view_signature(v):
            self.view = v = self.factory.view()
            self.view_sig = self.view_signature(v)
        return v

    @staticmethod
    def view_signature(v):
        return [stat_sig(v.registry_path)] + [stat_sig(s.config_path) for s in v.setups]

    # -- what a page asks for
    def handle(self, ws, raw):
        try:
            msg = json.loads(raw)
        except ValueError:
            return
        if not isinstance(msg, dict):
            return
        kind = msg.get("type")
        if kind in ("config_preview", "config_save", "config_browse"):  # BUL-52: the only messages that write or list folders
            self.config_request(ws, kind, msg)
            return
        if isinstance(kind, str) and kind.startswith("setup_"):  # BUL-75: the setup page
            self.setup_request(ws, kind, msg)
            return
        if kind == "doctor_run":  # starts the doctor; the doctor checks the token
            why = self.doctor.request(msg)
            if why:
                self.send(ws, {"type": "doctor_notice", "text": why})
            return
        with self.lock:
            c = self.conns.get(ws)
            if c is None:
                return
            if kind == "unfollow":
                c.follow = None
            elif kind == "select" and isinstance(msg.get("project"), str):
                c.sel, c.follow = msg["project"][:100], None
            elif kind == "follow":
                self.follow(ws, c, msg)

    def config_request(self, ws, kind, msg):
        """A config message: preview a change, save it, or list a folder. The WebSocket already refused a foreign Host or
        Origin; this checks the token. The reply carries the message's id."""
        rid = msg.get("id") if isinstance(msg.get("id"), (str, int)) else None
        reply = lambda body: self.send(ws, dict(body, type="config_result", id=rid, kind=kind))
        with self.lock:
            c = self.conns.get(ws)
        if c is None or c.remote:  # BUL-61: a phone is view-only. Refused before any token check, prompt or unlock.
            return reply({"ok": False, "problems": [REMOTE_READ_ONLY]})
        token = msg.get("token")
        if not isinstance(token, str) or not hmac.compare_digest(token.encode(), self.doctor.token.encode()):
            return reply({"ok": False, "problems": ["refused: missing or wrong token"]})
        view = self.factory.view()
        project = msg.get("project")
        setup = view.by_slug.get(project[:100]) if isinstance(project, str) else (view.setups[0] if len(view.setups) == 1 and project is None else None)
        if setup is None:
            return reply({"ok": False, "problems": ["refused: unknown project"]})
        editor = self.factory.editor
        ctx = editor.context(setup, Doctor.engine_dir(view), view.global_dir)
        if kind == "config_browse":
            scope, rel = msg.get("scope"), msg.get("path")
            return reply(dict(editor.list_folder(ctx, scope, rel if isinstance(rel, str) else ""), scope=scope))
        try:
            reply(editor.apply(ctx, msg, kind == "config_save"))
        except Exception as e:  # a bug must say so on the page, not leave it waiting
            print("factory-dashboard: config save: %r" % (e,), file=sys.stderr)
            traceback.print_exc()
            reply({"ok": False, "problems": ["The save failed (%s); nothing was written." % type(e).__name__]})

    def setup_request(self, ws, kind, msg):
        """A setup message (BUL-75): state, browse, detect, preview, run. A page that came in through Tailscale is refused
        first; then the page's token is checked. Only setup_run writes (through init), and only after the owner's macOS
        confirmation of the folder and the commands. The reply carries the message's id."""
        rid = msg.get("id") if isinstance(msg.get("id"), (str, int)) else None
        reply = lambda body: self.send(ws, dict(body, type="config_result", id=rid, kind=kind))
        with self.lock:
            c = self.conns.get(ws)
        if c is None or c.remote:
            return reply({"ok": False, "problems": [SETUP_LOCAL_ONLY]})
        token = msg.get("token")
        if not isinstance(token, str) or not hmac.compare_digest(token.encode(), self.doctor.token.encode()):
            return reply({"ok": False, "problems": ["refused: missing or wrong token"]})
        try:
            reply(self.setup_answer(kind, msg))
            if kind == "setup_state":
                self.send(ws, self.setup.snapshot())  # the last setup run, or the one in progress: to the page that asks, on this Mac only
        except Exception as e:  # a bug must say so on the page, not leave it waiting
            print("factory-dashboard: setup: %r" % (e,), file=sys.stderr)
            traceback.print_exc()
            reply({"ok": False, "problems": ["Setup failed (%s); nothing was changed." % type(e).__name__]})

    def setup_answer(self, kind, msg):
        view = self.factory.view()
        engine = Doctor.engine_dir(view)
        if not os.path.isfile(os.path.join(engine, "scripts", "factory-init.sh")):
            return {"ok": False, "problems": ["Cannot find the Bullet Farm engine (looked in %s). Put its folder in %s (one line)."
                                              % (engine, os.path.join(view.global_dir, "factory-engine"))]}
        if kind == "setup_state":
            return {"ok": True, "prereqs": setupflow.prerequisites(engine), "engine": engine, "factory_dir": view.global_dir,
                    "projects": [{"slug": s.slug, "name": s.name, "repo": s.repo} for s in view.setups if os.path.isfile(s.config_path)],
                    "home": setupflow.home(), "run": self.setup.snapshot()["state"]}
        if kind == "setup_browse":
            b = setupflow.browse(msg.get("path"))
            return {"ok": False, "problems": [b["problem"]]} if "problem" in b else dict(b, ok=True)
        repo, why = setupflow.repo_top(msg.get("folder"))
        if repo is None:
            return {"ok": False, "problems": [why]}
        if kind == "setup_detect":
            slug = msg.get("slug") if isinstance(msg.get("slug"), str) and setupflow.SLUG_RE.match(msg["slug"]) else None
            d = setupflow.detect(engine, repo, slug)
            if not d["ok"]:
                return {"ok": False, "problems": [d["problem"]]}
            if d["config_text"] is not None:
                d["config_text"] = "\n".join(redact(x) for x in d["config_text"].splitlines())
            return dict(d, folder=repo)
        config_exists = os.path.isfile(setupflow.config_path(repo))
        clean, problems = setupflow.clean_values(msg.get("values"), config_exists)
        if problems:
            return {"ok": False, "problems": problems}
        if kind == "setup_preview":
            p = setupflow.preview(engine, repo, clean, config_exists)
            if p.get("config"):
                p["config"] = "\n".join(redact(x) for x in p["config"].splitlines())
            return dict(p, folder=repo)
        if kind == "setup_run":
            if self.setup.state["running"]:
                return {"ok": False, "problems": ["A setup run is already in progress."]}
            if not self.confirm(setupflow.confirm_reason(repo, clean, config_exists)):
                return {"ok": False, "problems": ["Nothing was written: the macOS confirmation was cancelled or failed."]}
            why = self.setup.start(repo, clean, engine)
            return {"ok": why is None, "problems": [why] if why else [], "folder": repo}
        return {"ok": False, "problems": ["unknown setup request"]}

    def confirm(self, reason):
        """The macOS password or Touch ID prompt, one at a time. True only when the owner confirmed."""
        editor = self.factory.editor
        if not editor.prompt_lock.acquire(blocking=False):
            return False
        try:
            ok, _ = editor.confirm(reason)
        finally:
            editor.prompt_lock.release()
        return ok

    def follow(self, ws, c, msg):
        view = self.current_view()
        name = msg.get("name") if isinstance(msg.get("name"), str) else ""
        try:
            setups = view.select(c.sel)
        except KeyError:
            return self.send(ws, {"type": "reload"})
        r = resolve_log(setups, name)
        if not r:
            return self.send(ws, {"type": "log", "name": name, "reset": True, "text": "", "error": "no such log"})
        try:
            tail = max(1, min(int(msg.get("tail", 500)), 20000))
        except (TypeError, ValueError):
            tail = 500
        grep = msg.get("grep") if isinstance(msg.get("grep"), str) else ""
        path, prefix, rest = r
        c.follow = f = {"name": name, "tail": tail, "grep": grep, "pretty": bool(msg.get("pretty")) and is_run_log(path),
                        "only": only_slug_for(view, setups, prefix, rest)}
        self.reset_follow(ws, f, path)

    def reset_follow(self, ws, f, path):
        """Send the log's tail from scratch and remember where it ended. Call with the lock held."""
        try:
            with open(path, "rb") as fh:
                st = os.fstat(fh.fileno())
                start = max(0, st.st_size - SIZE_CAP_BYTES)
                fh.seek(start)
                data = fh.read(st.st_size - start)
        except OSError:
            return
        if start:
            data = data.split(b"\n", 1)[-1]
            start = st.st_size - len(data)
        cut = data.rfind(b"\n") + 1
        f["ino"], f["offset"] = st.st_ino, start + cut
        text = shape(data[:cut].decode("utf-8", errors="replace"), f["tail"], f["grep"], f["pretty"], f["only"])
        self.send(ws, {"type": "log", "name": f["name"], "reset": True, "text": text})

    def step_follows(self, view):
        with self.lock:
            for ws, c in list(self.conns.items()):
                f = c.follow
                if not f:
                    continue
                try:
                    r = resolve_log(view.select(c.sel), f["name"])  # missing for a moment while a log is being rotated
                    st = os.stat(r[0]) if r else None
                except (KeyError, OSError):
                    r = st = None
                if st is None:
                    continue
                path = r[0]
                if st.st_ino != f["ino"] or st.st_size < f["offset"]:  # replaced, rotated or truncated: start again
                    self.reset_follow(ws, f, path)
                elif st.st_size > f["offset"]:
                    text, f["offset"] = read_log_part(path, f["offset"], st.st_size)
                    text = shape(text, 20000, f["grep"], f["pretty"], f["only"]) if text else ""
                    if text:
                        self.send(ws, {"type": "log", "name": f["name"], "reset": False, "text": text})

    # -- the watcher thread
    def push(self, view, kind):
        """Send each open page the message of this kind for the project it looks at, built once per project."""
        with self.lock:
            wants = {}
            for ws, c in self.conns.items():
                wants.setdefault(c.sel, []).append(ws)
        for sel, targets in wants.items():
            try:
                if kind == "status":
                    msg = {"type": "status", "project": sel, "data": build_status(view, sel)}
                else:
                    setups = view.select(sel)
                    msg = {"type": "live", "project": sel, "live": live_state(view, setups),
                           "rate_limit": latest_rate_limit(view, setups)}
            except KeyError:  # the project is gone from the registry: the page fetches again and falls back to all
                msg = {"type": "reload"}
            text = json.dumps(msg)
            for ws in targets:
                self.send(ws, text)

    def run(self):
        view = self.current_view()
        sigs = {"live": live_signature(view), "status": status_signature(view)}
        pushed = {"status": float("-inf"), "live": float("-inf")}
        while not self.stopped.wait(WATCH_SECONDS):
            try:
                view = self.current_view()
                now = time.monotonic()
                new = {"live": live_signature(view), "status": status_signature(view)}
                sent_status = False
                for kind in ("status", "live"):
                    if new[kind] == sigs[kind]:
                        continue
                    if not self.count():  # nobody to tell: a page that opens later fetches the whole state
                        sigs[kind] = new[kind]
                    elif now - pushed[kind] >= PUSH_GAP:
                        sigs[kind], pushed[kind] = new[kind], now
                        if kind == "live" and sent_status:
                            continue  # the status message just sent carries the live state too
                        self.push(view, kind)
                        sent_status = sent_status or kind == "status"
                self.drop_stalled()
                self.step_follows(view)
            except Exception as e:  # one unreadable file must not stop the watching
                print("factory-dashboard: watcher: %r" % (e,), file=sys.stderr)


# ---------------------------------------------------------------- http

DEFAULT_PORT = 27272
ALLOWED_HOSTS = ("127.0.0.1", "localhost", "::1", "bulletfarm.localhost")


REMOTE_READ_ONLY = "Config cannot be changed from a phone: this page is view-only here. Change it at the factory Mac."
# Headers that only a proxy such as tailscale serve adds. A request with any of them did not come from a local browser,
# whatever its Host says: a tailnet peer can send "Host: localhost" through the proxy.
PROXY_HEADERS = ("Tailscale-User-Login", "Tailscale-User-Name", "Tailscale-Headers-Info", "X-Forwarded-For",
                 "X-Forwarded-Host", "X-Forwarded-Proto", "Forwarded", "X-Real-Ip")
HOST_RE = re.compile(r"^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$")


def remote_setting(reg, setups):
    """(host, login) when dashboard.tailscale_host and dashboard.tailscale_login are both set and valid, else None. Mac-wide:
    the registry's global: block when there is one, else the one factory.yaml."""
    d = None
    if reg:
        g = reg.get("global")
        d = g.get("dashboard") if isinstance(g, dict) else None
    elif setups:
        d = dig_map(setups[0].cfg, "dashboard")
    if not isinstance(d, dict):
        return None
    host, login = d.get("tailscale_host"), d.get("tailscale_login")
    if not isinstance(host, str) or not isinstance(login, str):
        return None
    host, login = host.strip().lower().rstrip("."), login.strip().lower()
    if not HOST_RE.match(host) or not login or re.search(r"\s", login):
        return None
    return host, login


def split_host(value):
    """'127.0.0.1:8765' -> ('127.0.0.1', 8765); '[::1]:8765' -> ('::1', 8765); no port -> (name, None). Lower case."""
    value = (value or "").strip().lower()
    if value.startswith("[") and "]" in value:
        name, _, rest = value[1:].partition("]")
        port = rest[1:] if rest.startswith(":") else ""
    elif value.count(":") == 1:
        name, _, port = value.partition(":")
    else:
        name, port = value, ""
    return name, (None if not port else int(port) if port.isdigit() else -1)


def route(factory, target, remote=False):
    """GET target -> (status, body, content type)."""
    u = urlparse(target)
    q = {k: v[0] for k, v in parse_qs(u.query).items()}
    try:
        if u.path == "/":
            try:
                with open(PAGE, "rb") as f:
                    return 200, f.read(), "text/html; charset=utf-8"
            except FileNotFoundError:
                return 503, NO_BUILD_HELP % (PAGE, WEB_DIR), "text/plain; charset=utf-8"
        if u.path.startswith("/assets/"):
            a = read_asset(u.path)
            return (200, a[0], a[1]) if a else (404, "not found", "text/plain")
        view = factory.view()
        if u.path == "/api/config":
            return 200, json.dumps(build_config(view, factory.port, factory.editor, remote)), "application/json"
        sel = q.get("project") or "all"
        try:
            setups = view.select(sel)
        except KeyError:
            return 404, json.dumps({"error": "no such project: %s" % sel}), "application/json"
        if u.path == "/api/status":
            return 200, json.dumps(build_status(view, sel)), "application/json"
        if u.path == "/api/flow":
            if len(setups) != 1:  # a flow metric covers one project's statuses and history
                return 200, json.dumps({"needs_project": True, "projects": [s.slug for s in setups]}), "application/json"
            return 200, json.dumps(build_flow(setups[0], q)), "application/json"
        if u.path == "/api/live":
            return 200, json.dumps(live_state(view, setups)), "application/json"
        if u.path == "/api/logs":
            return 200, json.dumps(list_logs(setups)), "application/json"
        if u.path == "/api/log":
            r = resolve_log(setups, q.get("name"))
            if not r:
                return 404, "no such log", "text/plain"
            p, prefix, rest = r
            tail = max(1, min(int(q.get("tail", "500")), 20000))
            pretty = q.get("pretty") == "1" and is_run_log(p)
            return 200, read_tail(p, tail, q.get("grep", ""), pretty, only_slug_for(view, setups, prefix, rest)), "text/plain; charset=utf-8"
    except Exception as e:  # one unreadable file must not drop the connection and blank the page
        print("factory-dashboard: %s: %r" % (u.path, e), file=sys.stderr)
        return 500, "error: %s" % e, "text/plain"
    return 404, "not found", "text/plain"


class App:
    """The one server: HTTP for the page and the API, and the WebSocket upgrade at /ws."""

    def __init__(self, factory):
        self.factory, self.port, self.hub = factory, factory.port, Hub(factory)
        # The page's own origin is the only one allowed to open the socket (browsers do not apply the same-origin rule).
        names = ["[%s]" % h if ":" in h else h for h in ALLOWED_HOSTS]
        self.origins = ["http://%s:%d" % (n, self.port) for n in names]
        self.csp = self.make_csp(None)
        self.remote_cache = (-100.0, None)

    def make_csp(self, remote_host):
        extra = [o.replace("http://", "ws://") for o in self.origins if "[" not in o]  # CSP has no bracketed IPv6 source; 'self' covers it
        if remote_host:
            extra.append("wss://" + remote_host)
        return ("default-src 'self'; style-src 'self' 'unsafe-inline'; script-src 'self'; img-src 'self' data:; "
                "connect-src 'self' " + " ".join(extra))

    def remote_setting(self):
        """(host, login) from the config, read at most every 3 seconds; None when the setting is off."""
        now = time.monotonic()
        if now - self.remote_cache[0] > 3.0:
            self.remote_cache = (now, self.factory.view().remote)
        return self.remote_cache[1]

    def classify(self, request):
        """('local', None), ('remote', host) or (None, why). A request is remote when the setting is on and it carries the
        Tailscale host and the allowed login. With the setting off, only the loopback Host check applies, as before."""
        h = request.headers
        try:
            host = split_host(h.get("Host"))
            proxied = any(h.get(n) is not None for n in PROXY_HEADERS)
            login = h.get("Tailscale-User-Login")
        except Exception:  # a header sent twice
            return None, "forbidden host"
        local = host[0] in ALLOWED_HOSTS
        if local and not proxied:
            return "local", None
        setting = self.remote_setting()
        if setting is None:
            return ("local", None) if local else (None, "forbidden host")
        name, want = setting
        if host[0] != name or host[1] not in (None, 443):  # serve on 443 sends no port; "Host: localhost" through serve is refused too
            return None, "forbidden host"
        if not isinstance(login, str) or login.strip().lower() != want:
            return None, "forbidden login"
        return "remote", name

    def reply(self, status, body, ctype, remote_host=None):
        data = body if isinstance(body, bytes) else body.encode("utf-8")
        headers = Headers([("Content-Type", ctype), ("Content-Length", str(len(data))), ("Cache-Control", "no-store"),
                           ("X-Content-Type-Options", "nosniff"),
                           ("Content-Security-Policy", self.make_csp(remote_host) if remote_host else self.csp),
                           ("Connection", "close")])
        reason = {200: "OK", 403: "Forbidden", 404: "Not Found", 500: "Internal Server Error", 503: "Service Unavailable"}.get(status, "Error")
        return Response(status, reason, headers, data)

    def process_request(self, conn, request):
        """None lets a WebSocket upgrade go on; anything else is the HTTP reply."""
        kind, info = self.classify(request)
        if kind is None:
            return self.reply(403, info, "text/plain")
        remote_host = info if kind == "remote" else None
        upgrade = "websocket" in (request.headers.get("Upgrade") or "").lower()
        if upgrade:
            if kind == "remote":
                good = request.headers.get("Origin") == "https://" + remote_host
            else:
                good = split_host(request.headers.get("Host"))[1] == self.port and request.headers.get("Origin") in self.origins
            if not good:  # a missing Origin fails here
                return self.reply(403, "forbidden origin", "text/plain")
            return None if urlparse(request.path).path == "/ws" else self.reply(404, "not found", "text/plain")
        status, body, ctype = route(self.factory, request.path, kind == "remote")
        if status == 200 and urlparse(request.path).path == "/":  # the token the page sends to start a doctor run
            body = body.replace(b"__DOCTOR_TOKEN__", self.hub.doctor.token.encode())
        return self.reply(status, body, ctype, remote_host)

    def handler(self, ws):
        q = parse_qs(urlparse(ws.request.path).query)
        remote = self.classify(ws.request)[0] == "remote"
        self.hub.add(ws, (q.get("project") or ["all"])[0][:100], remote)
        try:
            for raw in ws:
                self.hub.handle(ws, raw)
        except ConnectionClosed:
            pass
        finally:
            self.hub.remove(ws)


def listen(host, port, family):
    sock = socket.socket(family, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if family == socket.AF_INET6:  # IPv6 only, so no other program can hold that side
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    try:
        sock.bind((host, port))
    except OSError:
        sock.close()
        raise
    sock.listen(64)
    return sock


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[1])
    ap.add_argument("--factory-dir", "--global-dir", dest="global_dir",
                    help="the factory dir: projects.yaml, the run lock and watcher-status.json (default: derived from --config)")
    ap.add_argument("--config", help="factory.yaml of the one project, when there is no registry (default: $FACTORY_CONFIG or ./factory.yaml)")
    ap.add_argument("--port", type=int, default=DEFAULT_PORT)
    ap.add_argument("--state-dir", help="override paths.state_dir (one project)")
    ap.add_argument("--log-dir", help="override paths.log_dir (one project)")
    args = ap.parse_args()
    factory = Factory(args, args.port)
    view = factory.view()
    if view.mode == "single" and view.setups[0].problem and not (args.state_dir and args.log_dir):
        print("factory-dashboard: %s (pass --factory-dir with a registry, --config, or --state-dir and --log-dir)" % view.setups[0].problem, file=sys.stderr)
        return 2
    try:
        sock = listen("127.0.0.1", args.port, socket.AF_INET)
    except OSError as e:
        print("factory-dashboard: cannot listen on 127.0.0.1:%d: %s" % (args.port, e), file=sys.stderr)
        return 1
    factory.port = port = sock.getsockname()[1]  # --port 0 picks a free one
    app = App(factory)
    servers = [serve(app.handler, sock=sock, process_request=app.process_request, max_size=1 << 16)]
    try:
        servers.append(serve(app.handler, sock=listen("::1", port, socket.AF_INET6), process_request=app.process_request,
                             max_size=1 << 16))
    except OSError as e:  # IPv6 off, or the port is held on ::1: the IPv4 side still works
        print("factory-dashboard: not listening on ::1 port %d: %s" % (port, e), file=sys.stderr)
    print("factory dashboard for %s: http://127.0.0.1:%d/ and http://bulletfarm.localhost:%d/  (factory dir %s)" % (
        ", ".join(s.name for s in view.setups) or "no projects", port, port, view.global_dir), flush=True)
    for p in view.registry_problems:
        print("factory-dashboard: %s" % p, file=sys.stderr)
    if not os.path.isfile(PAGE):
        print("factory-dashboard: " + NO_BUILD_HELP % (PAGE, WEB_DIR), file=sys.stderr)
    for s in view.setups:
        if not os.path.isdir(s.state_dir):
            print("factory-dashboard: no state dir at %s for %s" % (s.state_dir, s.slug), file=sys.stderr)
    threading.Thread(target=app.hub.run, daemon=True).start()
    for extra in servers[1:]:
        threading.Thread(target=extra.serve_forever, daemon=True).start()
    def on_term(signum, frame):  # launchd and the stop script send SIGTERM: leave through the code below
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, on_term)
    try:
        servers[0].serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        app.hub.doctor.stop()  # a run in progress is stopped with the server
        app.hub.setup.stop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
