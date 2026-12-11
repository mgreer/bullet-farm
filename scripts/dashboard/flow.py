"""Flow metrics from the issue state history that sync-board.sh caches (board-history.json).

Pure functions over plain data, no I/O: factory-dashboard.py reads the files and calls build_flow().
The definitions of every metric (start, end, what is left out) are in docs/factory/dashboard.md; keep them in step.

History shape: { "KEY-1": { "created_at": iso, "updated_at": iso, "changes": [ {"from": state|null, "to": state, "at": iso} ] } }
"""
import math
from datetime import datetime, timedelta, timezone

MIN_SAMPLE = 5  # a percentile of fewer issues says there is too little data
DAY = 86400.0
SIZES = ("S", "M", "L")


def epoch(iso):
    try:
        return datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp()
    except (AttributeError, ValueError):
        return None


def percentile(values, p):
    """Linear interpolation between closest ranks; None for no values."""
    v = sorted(values)
    if not v:
        return None
    k = (len(v) - 1) * p / 100.0
    lo, hi = math.floor(k), math.ceil(k)
    return v[lo] + (v[hi] - v[lo]) * (k - lo)


def summary(values):
    """n, median and 85th percentile; the percentiles are None (too_little) below MIN_SAMPLE values."""
    n = len(values)
    ok = n >= MIN_SAMPLE
    return {"n": n, "too_little": not ok, "p50": percentile(values, 50) if ok else None, "p85": percentile(values, 85) if ok else None}


def day_start(d):
    return datetime.strptime(d, "%Y-%m-%d").timestamp()  # local midnight


def day_str(t):
    return datetime.fromtimestamp(t).strftime("%Y-%m-%d")


def week_start(t):
    d = datetime.fromtimestamp(t)
    return (d - timedelta(days=d.weekday())).strftime("%Y-%m-%d")


class Issue:
    """One issue's timeline. `start` and `end` are epochs; intervals are (state, from_t, to_t)."""

    def __init__(self, key, board_issue, hist, now, statuses):
        self.done_name = statuses["done"]
        self.key = key
        self.url = board_issue.get("url")
        self.title = board_issue.get("title")
        self.labels = board_issue.get("labels") or []
        self.current = board_issue.get("state")
        self.size = next((l for l in self.labels if l in SIZES), None)
        self.created = epoch(hist.get("created_at")) or epoch(board_issue.get("created_at"))
        changes = []
        for c in hist.get("changes") or []:
            t = epoch(c.get("at"))
            if t is not None and c.get("to"):
                changes.append((t, c.get("from"), c["to"]))
        changes.sort(key=lambda c: c[0])
        self.changes = changes
        # the state the issue was created in: where the first change came from, else where it is now
        self.initial = (changes[0][1] if changes and changes[0][1] else (self.current if not changes else None))
        self.done_at = None
        if changes and changes[-1][2] == statuses["done"]:
            self.done_at = changes[-1][0]
        elif not changes and self.current == statuses["done"] and board_issue.get("completed_at"):
            self.done_at = epoch(board_issue["completed_at"])
        self.intervals = self._intervals(now)

    def _intervals(self, now):
        out = []
        if self.created is None:
            return out
        t0, state = self.created, self.initial
        for t, frm, to in self.changes:
            if state is None:
                state = frm
            if state is not None and t > t0:
                out.append((state, t0, t))
            t0, state = max(t, t0), to
        if state is not None:
            end = self.done_at if self.done_at is not None and state == self.done_name else now
            out.append((state, t0, max(end, t0)))
        return out

    def state_at(self, t):
        if self.created is None or t < self.created:
            return None
        for s, a, b in self.intervals:
            if a <= t < b:
                return s
        return self.intervals[-1][0] if self.intervals and t >= self.intervals[-1][2] else None

    def first_entry(self, names):
        for t, _, to in self.changes:
            if to in names:
                return t
        return None


def build_flow(setup_statuses, labels_cfg, board_issues, history, runs, start, end, now, issue_url=None):
    """Every metric for issues and events inside [start, end) (epochs). Statuses and labels are the project's own."""
    st = setup_statuses
    q_label = labels_cfg.get("agent_question", "agent-question")
    issues, no_history = [], 0
    for b in board_issues:
        h = history.get(b.get("key"))
        if not isinstance(h, dict):
            no_history += 1
            continue
        issues.append(Issue(b["key"], b, h, now, st))
    end_eff = min(end, now)
    ref = lambda i: {"key": i.key, "url": i.url, "title": i.title}

    # --- cumulative flow: issues per state at the end of each day
    order = [st[k] for k in ("spec", "ready_to_implement", "in_progress", "in_review", "ready", "needs_action", "done") if k in st]
    seen = set()
    for i in issues:
        seen.update(s for s, _, _ in i.intervals)
    states = order + sorted(s for s in seen if s not in order)
    days, d = [], start
    while d < end_eff:
        t = min(d + DAY, now)  # end of the day, or now for today
        counts = {}
        for i in issues:
            s = i.state_at(t - 1e-6)
            if s is not None:
                counts[s] = counts.get(s, 0) + 1
        days.append({"day": day_str(d), "counts": counts})
        d += DAY
    cfd = {"states": [s for s in states if any(x["counts"].get(s) for x in days)], "days": days}

    # --- lead and cycle time, issues done in the range
    done = [i for i in issues if i.done_at is not None and start <= i.done_at < end]
    lead, cycle, cycle_missing = [], [], 0
    for i in done:
        if i.created is not None and i.done_at >= i.created:
            lead.append({**ref(i), "hours": round((i.done_at - i.created) / 3600, 2), "done_at": datetime.fromtimestamp(i.done_at, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "size": i.size})
        s = i.first_entry({st["in_progress"]})
        if s is None:
            s = i.first_entry({st["in_review"]})  # skipped In Progress: count from the first In Review
        if s is None and i.changes:
            s = i.changes[0][0]  # skipped both: count from the first change away from the initial state
        if s is not None and i.done_at >= s:
            cycle.append({**ref(i), "hours": round((i.done_at - s) / 3600, 2), "done_at": datetime.fromtimestamp(i.done_at, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "size": i.size, "start": s})
        else:
            cycle_missing += 1
    lead_s, cycle_s = summary([x["hours"] for x in lead]), summary([x["hours"] for x in cycle])
    lead_s["points"], cycle_s["points"], cycle_s["missing"] = lead, cycle, cycle_missing

    # --- time in each state (done in range), median and 85th percentile per state
    per_issue, by_state = [], {}
    for i in done:
        t = {}
        for s, a, b in i.intervals:
            t[s] = t.get(s, 0) + (b - a)
        t.pop(st["done"], None)
        per_issue.append({**ref(i), "hours": {s: round(v / 3600, 2) for s, v in t.items()}})
        for s, v in t.items():
            by_state.setdefault(s, []).append(v / 3600)
    state_time = {"per_issue": per_issue, "by_state": {s: summary(v) for s, v in by_state.items()},
                  "order": [s for s in order if s in by_state] + sorted(s for s in by_state if s not in order)}

    # --- runs per issue (agent run time, split evenly when one run did several issues)
    run_secs, run_cost, run_count = {}, {}, {}
    for r in runs:
        ks = r.get("issues") or []
        for k in ks:
            run_secs[k] = run_secs.get(k, 0) + (r.get("wall_seconds") or 0) / len(ks)
            run_cost[k] = run_cost.get(k, 0) + (r.get("cost_usd") or 0) / len(ks)
            run_count.setdefault(k, []).append(epoch(r.get("started_at")) or epoch(r.get("ended_at")))

    # --- flow efficiency: agent run time / cycle time
    eff, eff_skipped = [], 0
    for c in cycle:
        secs = run_secs.get(c["key"])
        if not secs:
            eff_skipped += 1
            continue
        eff.append({**{k: c[k] for k in ("key", "url", "title", "done_at")}, "percent": round(min(100.0, 100 * secs / (c["hours"] * 3600)), 1) if c["hours"] > 0 else None,
                    "agent_hours": round(secs / 3600, 2), "cycle_hours": c["hours"]})
    eff = [e for e in eff if e["percent"] is not None]
    eff_s = summary([e["percent"] for e in eff])
    eff_s["points"], eff_s["skipped"] = eff, eff_skipped

    # --- work in progress per day, and the age of open issues
    wip_states = {st["in_progress"], st["in_review"]}
    wip = [{"day": x["day"], "count": sum(v for s, v in x["counts"].items() if s in wip_states)} for x in cfd["days"]]
    p85_cycle = cycle_s["p85"]
    aging = []
    for i in issues:
        if i.current in wip_states and i.done_at is None:
            s = i.first_entry({st["in_progress"]})
            if s is not None:
                aging.append({**ref(i), "state": i.current, "age_hours": round((now - s) / 3600, 2)})
    aging.sort(key=lambda a: -a["age_hours"])

    # --- throughput per week
    weeks = {}
    d = start
    while d < end_eff:
        weeks.setdefault(week_start(d), 0)
        d += DAY
    for i in done:
        w = week_start(i.done_at)
        weeks[w] = weeks.get(w, 0) + 1
    throughput = [{"week": w, "done": weeks[w]} for w in sorted(weeks)]

    # --- waiting on the owner: visits to Needs action, Ready, and Spec for issues that carry the question label
    wait_rows, visits = {}, {}
    for i in issues:
        for s, a, b in i.intervals:
            if s == st["done"]:
                continue
            if s == st["spec"] and q_label not in i.labels:
                continue
            if s not in (st["needs_action"], st["ready"], st["spec"]):
                continue
            a2, b2 = max(a, start), min(b, end_eff)
            if b2 <= a2:
                continue
            h = (b2 - a2) / 3600
            visits.setdefault(s, []).append(h)
            r = wait_rows.setdefault((i.key, s), {**ref(i), "state": s, "hours": 0.0, "open": False})
            r["hours"] = round(r["hours"] + h, 2)
            r["open"] = r["open"] or (b >= now and i.current == s)
    waiting = {"by_state": {s: dict(summary(v), total_hours=round(sum(v), 1)) for s, v in visits.items()},
               "rows": sorted(wait_rows.values(), key=lambda r: -r["hours"])[:30]}

    # --- rework
    back = set(x for x in (st["in_progress"], st["in_review"], st["ready"]))
    rw = {"sent_back": [], "parked": [], "rerun": []}
    for i in issues:
        for t, frm, to in i.changes:
            if not (start <= t < end):
                continue
            if to == st["ready_to_implement"] and frm in back:
                rw["sent_back"].append({**ref(i), "at": datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "from": frm})
            elif to == st["needs_action"]:
                rw["parked"].append({**ref(i), "at": datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "from": frm})
    by_key = {i.key: i for i in issues}
    for k, ts in run_count.items():
        n = len([t for t in ts if t is not None and start <= t < end])
        if n > 1 and k in by_key:
            rw["rerun"].append({**ref(by_key[k]), "runs": n})
    rw["rerun"].sort(key=lambda r: -r["runs"])
    for k in ("sent_back", "parked"):
        rw[k].sort(key=lambda r: r["at"], reverse=True)
    rework = dict(rw)
    rework["issues"] = len({r["key"] for v in rw.values() for r in v})

    # --- cost and run time per finished issue, by size
    sizes = {}
    for i in done:
        k = i.size or "no size"
        e = sizes.setdefault(k, {"size": k, "issues": 0, "no_runs": 0, "costs": [], "seconds": []})
        e["issues"] += 1
        if i.key in run_secs:
            e["costs"].append(run_cost[i.key])
            e["seconds"].append(run_secs[i.key])
        else:
            e["no_runs"] += 1
    cost_by_size = []
    for k in list(SIZES) + ["no size"]:
        e = sizes.get(k)
        if not e:
            continue
        c, s = e.pop("costs"), e.pop("seconds")
        cost_by_size.append({**e, "cost_total": round(sum(c), 2), "cost_mean": round(sum(c) / len(c), 2) if c else None, "cost_median": round(percentile(c, 50), 2) if c else None,
                             "seconds_mean": round(sum(s) / len(s)) if s else None, "seconds_median": round(percentile(s, 50)) if s else None})
    return {
        "range": {"from": day_str(start), "to": day_str(end - 1), "start": start, "end": end},
        "issues_with_history": len(issues), "issues_without_history": no_history,
        "cfd": cfd, "lead": lead_s, "cycle": cycle_s, "state_time": state_time, "efficiency": eff_s,
        "wip": wip, "aging": {"issues": aging, "p85_cycle_hours": p85_cycle}, "throughput": throughput,
        "waiting": waiting, "rework": rework, "cost_by_size": cost_by_size, "done_in_range": len(done),
    }
