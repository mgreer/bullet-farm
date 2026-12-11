#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["websockets>=13,<17"]
# ///
"""Unit checks of scan_run_log's activity feed (BUL-59): groups opened by annotations and subagent starts, the calls
that belong to each, stable ids, the size limits, and logs without timestamps. Prints `FAIL: ...` per failed check and
`ws-test: N passed, M failed`."""
import importlib.util
import json
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("dash", os.path.join(HERE, "..", "factory-dashboard.py"))
dash = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dash)
passed = failed = 0


def check(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
    else:
        failed += 1
        print("FAIL: %s: want %r, got %r" % (name, want, got))


def ev(content, ts=None, parent=None):
    e = {"type": "assistant", "message": {"id": "m", "model": "m1", "content": content}}
    if ts:
        e["timestamp"] = ts
    if parent:
        e["parent_tool_use_id"] = parent
    return e


text = lambda t: {"type": "text", "text": t}
tool = lambda n, **i: {"type": "tool_use", "id": "t-" + n, "name": n, "input": i}
agent = lambda i, ty, d: {"type": "tool_use", "id": i, "name": "Task", "input": {"subagent_type": ty, "description": d}}


def scan(events, raw=()):
    with tempfile.TemporaryDirectory() as t:
        p = os.path.join(t, "run.log")
        with open(p, "w") as f:
            for e in events:
                f.write(json.dumps(e) + "\n")
            for r in raw:
                f.write(r + "\n")
        return dash.scan_run_log(p)["feed"]


T = lambda s: "2026-01-02T03:04:%02dZ" % s
feed = scan([
    {"type": "system", "subtype": "init"},
    ev([tool("Read", file_path="/a")], T(1)),
    ev([text("Plan it"), tool("Bash", command="ls\nls -l")], T(2)),
    ev([agent("a1", "implementer", "build"), agent("a2", "reviewer", "review")], T(3)),
    ev([tool("Grep", pattern="x")], T(4), parent="a1"),
    ev([tool("Read", file_path="/b")], T(5), parent="a2"),
    ev([text("sub words")], T(6), parent="a1"),
    ev([tool("WebFetch", url="https://x.example")], T(7), parent="a1"),
    ev([text("Done")], T(8)),
    {"type": "assistant", "message": {"content": "not a list"}},
], raw=["gate said hi"])
g = feed["groups"]
check("titles", [x["title"] for x in g], ["Starting", "Plan it", "implementer: build", "reviewer: review", "Done"])
check("kinds", [x["kind"] for x in g], ["start", "text", "agent", "agent", "text"])
check("ids are positions", [x["id"] for x in g], ["g0", "g1", "g2", "g3", "g4"])
check("calls before a title are in Starting", [c["detail"] for c in g[0]["calls"]], ["/a"])
check("a multi-line command is kept whole", g[1]["calls"][0]["detail"], "ls\nls -l")
check("a subagent's calls join its own group", [c["detail"] for c in g[2]["calls"]], ["x", "https://x.example"])
check("a parallel subagent's calls join its group", [c["detail"] for c in g[3]["calls"]], ["/b"])
check("a subagent's words are not a title", "sub words" in [x["title"] for x in g], False)
check("call counts", [x["call_count"] for x in g], [1, 1, 2, 1, 0])
check("group start times", [x["started_at"] for x in g], [T(1), T(2), T(3), T(3), T(8)])
check("call times", g[2]["calls"][1]["at"], T(7))
check("nothing omitted", (feed["omitted_groups"], [x["omitted_calls"] for x in g]), (0, [0] * 5))

# no timestamps (older logs) and no annotation yet
feed = scan([ev([tool("Bash", command="ls")]), ev([text("hello")])])
check("no timestamp: none shown", [x["started_at"] for x in feed["groups"]], [None, None])
check("no timestamp: call time", feed["groups"][0]["calls"][0]["at"], None)
check("an empty log has no groups", scan([{"type": "system"}]), {"groups": [], "omitted_groups": 0})
feed = scan([ev([tool("Bash", command="ls")], T(1))])
check("no annotation yet: Starting only", [x["title"] for x in feed["groups"]], ["Starting"])

# size limits
evs = [ev([text("title %d" % i), tool("Bash", command="c%d" % i)], T(i % 60)) for i in range(40)]
feed = scan(evs)
check("last 30 groups", [x["title"] for x in feed["groups"]][:2], ["title 10", "title 11"])
check("groups kept", len(feed["groups"]), 30)
check("groups left out are counted", feed["omitted_groups"], 10)
check("ids survive trimming", feed["groups"][0]["id"], "g10")
feed = scan([ev([text("t")], T(1))] + [ev([tool("Bash", command="c%d" % i)], T(2)) for i in range(70)])
gr = feed["groups"][0]
check("last 50 calls", (len(gr["calls"]), gr["calls"][0]["detail"], gr["calls"][-1]["detail"]), (50, "c20", "c69"))
check("calls left out are counted", (gr["call_count"], gr["omitted_calls"]), (70, 20))
feed = scan([ev([text("t" * 3000), tool("Bash", command="x" * 5000)], T(1))])
gr = feed["groups"][0]
check("a long command is cut and says so", (len(gr["calls"][0]["detail"]) < 2100, "3000 more characters" in gr["calls"][0]["detail"]), (True, True))
check("a long title is cut and says so", (len(gr["title"]) < 2100, "1000 more characters" in gr["title"]), (True, True))

# agent status and time (BUL-60)
def scan_subs(events):
    with tempfile.TemporaryDirectory() as t:
        p = os.path.join(t, "run.log")
        with open(p, "w") as f:
            for e in events:
                f.write(json.dumps(e) + "\n")
        return dash.scan_run_log(p)["subagents"]


def bgagent(i, ty, d):
    a = agent(i, ty, d)
    a["input"]["run_in_background"] = True
    return a


def result(i, ts=None, err=False, parent=None):
    e = {"type": "user", "message": {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": i, "content": "x", "is_error": err}]}}
    if ts:
        e["timestamp"] = ts
    if parent:
        e["parent_tool_use_id"] = parent
    return e


note = lambda i, st: {"type": "system", "subtype": "task_notification", "tool_use_id": i, "status": st}
view = lambda subs: [(s["type"], s["status"], s["started_at"], s["ended_at"]) for s in subs]

subs = scan_subs([
    ev([agent("a1", "implementer", "first")], T(1)),
    result("x-other", T(2)),  # some other tool's result
    result("a1", T(9), parent="a1"),  # a subagent's own call, not the agent's end
    result("a1", T(10)),
    ev([agent("a2", "implementer", "fix round")], T(20)),
    result("a2", T(30), err=True),
    ev([agent("a3", "reviewer", "review")], T(40)),
])
check("foreground: done, stopped, unfinished, two of one type",
      view(subs), [("implementer", "done", T(1), T(10)), ("implementer", "stopped", T(20), T(30)), ("reviewer", "running", T(40), None)])

subs = scan_subs([
    ev([bgagent("b1", "implementer", "bg")], T(1)),
    result("b1", T(2)),  # the launch returned
    ev([text("waiting")], T(5)),
    note("b1", "completed"),
    ev([text("it finished")], T(8)),
    ev([bgagent("b2", "reviewer", "bg2")], T(9)),
    result("b2", T(10)),
    note("b2", "stopped"),
])
check("background: running until the notification, ends at the next timestamp",
      view(subs), [("implementer", "done", T(1), T(8)), ("reviewer", "stopped", T(9), None)])
subs = scan_subs([ev([bgagent("b1", "implementer", "bg")], T(1)), result("b1", T(2))])
check("background: launch result does not end it", view(subs), [("implementer", "running", T(1), None)])
subs = scan_subs([ev([agent("b1", "implementer", "bg")], T(1)),
                  {"type": "system", "subtype": "task_started", "tool_use_id": "b1", "task_type": "local_agent", "is_backgrounded": True},
                  result("b1", T(2)), note("b1", "completed"), ev([text("x")], T(6))])
check("a task_started that says backgrounded counts", view(subs), [("implementer", "done", T(1), T(6))])
subs = scan_subs([ev([agent("n1", "implementer", "t")]), result("n1"), ev([agent("n2", "reviewer", "t")]),
                  ev([agent("n3", "x", "t")]), result("n3", err=True),
                  note("other-task", "completed"), {"type": "system", "subtype": "task_notification", "status": "completed"}])
check("no timestamps: status kept, no times", view(subs), [("implementer", "done", None, None), ("reviewer", "running", None, None), ("x", "stopped", None, None)])
check("a note for another task changes nothing", subs[1]["status"], "running")

print("ws-test: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
