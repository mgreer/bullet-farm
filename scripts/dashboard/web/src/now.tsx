import { useEffect, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { Button, Progress, SimpleGrid, Text } from "@mantine/core";
import { Ago, Card, Counting, Empty, ExtLink, Grid, IssueLink, Linkified, LogLink, Mute, Paged, Pill, ProjTag, Since, SubTitle, Tbl, Tone, useNow, type Tone as ToneT } from "./common";
import { HBars } from "./charts";
import { clock, failuresFirst, fmtDur, fmtTok, groupSeconds, localDay, parseDoctor, short, toolName, usd, when } from "./format";
import { useDash, type Any } from "./store";

/** One issue as a row: key, title with an optional meta line, size. */
export function IssueList({ issues, state, tone = "mute" }: { issues: Any[]; state?: boolean; tone?: ToneT }) {
  return (
    <Paged items={issues}>{(shown) => (
      <ul className="list">
        {shown.map((i: Any) => {
          const size = i.labels.find((l: string) => /^(S|M|L)$/.test(l));
          return (
            <li key={i.key} className="issue">
              <ExtLink text={i.key} url={i.url} />
              <div>
                <ProjTag slug={i.project} />{i.title}
                {(state || i.prs.length > 0) && (
                  <div className="meta">
                    {state && <Pill tone={tone}>{i.state}</Pill>}
                    {i.prs.map((u: string) => <span key={u} className="nw"><ExtLink text={"PR #" + u.split("/").pop()} url={u} /></span>)}
                  </div>
                )}
              </div>
              {size ? <Pill>{size}</Pill> : <span />}
            </li>
          );
        })}
      </ul>
    )}</Paged>
  );
}

function Kpis() {
  const { data: D } = useDash();
  const L = D.live, runs: Any[] = D.runs, today = localDay(Date.now());
  const day = D.series.days.find((d: Any) => d.day === today) || { cost: 0 };
  const total = runs.reduce((s, r) => s + (r.cost_usd || 0), 0), ok = runs.filter((r) => r.exit === 0).length;
  const items: Array<[string, string | number]> = [
    ["Running", L.runs.length ? L.runs.map((r: Any) => (r.issues || []).join(", ") || r.kind || "run").join(" + ") : "Nothing"],
    ["Queue", D.board.queue.length], ["In flight", D.board.in_flight.length], ["Needs you", D.board.attention.length],
    ["Cost today", usd(day.cost)], ["Cost total", usd(total)], ["Runs ok", runs.length ? `${ok}/${runs.length}` : "–"], ["Done", D.board.done],
  ];
  // Values wrap instead of being cut off; two columns on a phone.
  return (
    <SimpleGrid cols={{ base: 2, sm: 4, lg: 8 }} spacing="sm" mb="md" className="kpis">
      {items.map(([k, v]) => <div className="kpi" key={k}><b>{String(v)}</b><span>{k}</span></div>)}
    </SimpleGrid>
  );
}

/** Latest activity as a terminal: oldest at the top, newest at the bottom, groups closed by default. The box stays pinned
 * to the bottom while the reader is there and stays put once they scroll up; a group they opened stays open (ids are stable). */
export function ActivityFeed({ feed, slug, live }: { feed?: Any; slug?: string; live: boolean }) {
  const now = useNow(), box = useRef<HTMLDivElement>(null), pinned = useRef(true);
  const [open, setOpen] = useState<Set<string>>(new Set());
  const groups: Any[] = feed?.groups || [];
  const atBottom = (el: HTMLElement) => el.scrollHeight - el.scrollTop - el.clientHeight < 16;
  useLayoutEffect(() => { const el = box.current; if (el && pinned.current) el.scrollTop = el.scrollHeight; }, [feed]);
  // Opening or closing a group changes the height without a scroll: work out again whether the reader is at the bottom.
  useLayoutEffect(() => { const el = box.current; if (el) pinned.current = atBottom(el); }, [open]);
  const toggle = (id: string) => setOpen((s) => { const n = new Set(s); if (!n.delete(id)) n.add(id); return n; });
  return (
    <div className="act" ref={box} onScroll={(e) => { pinned.current = atBottom(e.currentTarget); }} data-testid="activity">
      {feed?.omitted_groups ? <div className="left">{feed.omitted_groups} earlier group{feed.omitted_groups === 1 ? "" : "s"} left out</div> : null}
      {groups.length === 0 && <div className="left">Nothing yet.</div>}
      {groups.map((g, i) => {
        const isOpen = open.has(g.id), secs = groupSeconds(groups, i, now, live), calls: Any[] = g.calls || [];
        return (
          <div className="grp" key={g.id}>
            <button type="button" className="gt" aria-expanded={isOpen} onClick={() => toggle(g.id)}>
              <span className="tri" aria-hidden="true">{isOpen ? "▼" : "▶"}</span>
              <span className="tt"><Linkified text={g.title} slug={slug} /></span>
              <span className="gm">{!isOpen && `${g.call_count} call${g.call_count === 1 ? "" : "s"}`}{!isOpen && secs != null && " · "}{secs != null && <span data-testid="spent">{fmtDur(secs)}</span>}</span>
            </button>
            {isOpen && (
              <div className="calls">
                {g.omitted_calls ? <div className="left">{g.omitted_calls} earlier call{g.omitted_calls === 1 ? "" : "s"} left out</div> : null}
                {calls.length === 0 && <div className="left">No calls yet.</div>}
                {calls.map((c, k) => <div className="call" key={k}><b>{toolName(c.name)}</b><code><Linkified text={c.detail || ""} slug={slug} /></code></div>)}
              </div>
            )}
          </div>
        );
      })}
    </div>
  );
}

/** An agent's status and time. Only a live run has anything Running or counting up; with no end information in the log
 * of a run that has ended, or no timestamps, there is a dash and no guess. */
function agentCells(a: Any, live: boolean): { status: ReactNode; time: ReactNode } {
  const t0 = a.started_at ? Date.parse(a.started_at) : NaN, t1 = a.ended_at ? Date.parse(a.ended_at) : NaN;
  const dash = <span className="mute">–</span>;
  if (a.status === "done" || a.status === "stopped") {
    return { status: <span className="st">{a.status === "done" ? "Done" : "Stopped"}</span>,
      time: isNaN(t0) || isNaN(t1) ? dash : <span>{fmtDur(Math.max(0, (t1 - t0) / 1000))}</span> };
  }
  if (live) return { status: <span className="st run">Running</span>, time: isNaN(t0) ? dash : <Counting t0={t0} /> };
  return { status: dash, time: dash };
}

function LiveRun({ r }: { r: Any }) {
  const { liveAt } = useDash(), now = useNow();
  const late = (now - liveAt) / 1000, cap = r.cap_minutes, pr = r.progress || {};
  const pct = cap ? Math.max(0, Math.min(100, (100 * (r.elapsed_seconds + late - r.slept_seconds)) / 60 / cap)) : 0;
  const tools = Object.entries(pr.tools || {}).sort((a: Any, b: Any) => b[1] - a[1]).slice(0, 8).map(([k, v]) => ({ label: toolName(k), title: k, val: v as number }));
  const runLive = r.alive !== false && !pr.result; // a run that has ended has nothing Running or counting up
  const subs: Any[] = (pr.subagents || []).slice().reverse(), models = Object.entries(pr.models || {}) as Array<[string, Any]>;
  return (
    <>
      <div className="row">
        <ProjTag slug={r.project} />
        <b>{(r.issues || []).length ? (r.issues as string[]).map((k, i) => <span key={k}>{i > 0 && ", "}<IssueLink k={k} slug={r.project} /></span>) : r.kind}</b>
        <Pill tone="ok">{r.kind || "run"}</Pill>
        <span className="nw">running {r.elapsed_seconds == null ? "–" : <Since secs={r.elapsed_seconds} />}</span>
        {cap ? <Mute>cap {cap} min ({r.size || "?"})</Mute> : null}
        {r.slept_seconds ? <Mute>{fmtDur(r.slept_seconds)} asleep, not counted</Mute> : null}
        <span className={r.idle_seconds + late > 600 ? "warn" : "mute"}>last output {r.idle_seconds == null ? "–" : <Counting t0={liveAt - r.idle_seconds * 1000} suf=" ago" />}</span>
        {r.alive ? null : <Tone tone="bad">pid {r.pid} not alive</Tone>}
      </div>
      {cap ? <Progress value={pct} mb="md" title={`${pct.toFixed(0)}% of the size cap`} /> : null}
      <Grid>
        <div>
          <SubTitle>Agents ({pr.subagent_count || 0} started)</SubTitle>
          {subs.length
            ? <Paged items={subs} size={6}>{(s) => <Tbl className="agents" head={[{ h: "Type" }, { h: "Status" }, { h: "Time", n: true }, { h: "Task" }]} rows={s.map((a: Any) => {
              const c = agentCells(a, runLive);
              return [<b key="t" className="nw">{a.type}</b>, <span key="s" className="nw">{c.status}</span>, c.time, <Linkified key="d" text={a.description} slug={r.project} />];
            })} />}</Paged>
            : <Empty>The orchestrator has not started a subagent yet.</Empty>}
          <SubTitle>Tools used</SubTitle>
          <HBars rows={tools} />
        </div>
        <div>
          <SubTitle>Model usage so far</SubTitle>
          <Tbl head={[{ h: "Model" }, { h: "New input", n: true }, { h: "Cache read", n: true }]}
            rows={models.map(([m, u]) => [short(m), fmtTok(u.input_tokens + u.cache_creation_tokens), fmtTok(u.cache_read_tokens)])} />
          <Text size="xs" c="dimmed" mt={6}>Output tokens and cost are reported when the run ends.</Text>
          <SubTitle>Latest activity</SubTitle>
          <ActivityFeed feed={pr.feed} slug={r.project} live={r.alive !== false} />
          {r.log ? <Text size="xs" c="dimmed" mt={6}><LogLink text="Open the full run log" name={r.log} /></Text> : null}
        </div>
      </Grid>
    </>
  );
}

/** Copies text to the clipboard. The page runs nothing itself: a fix is only shown and copied. */
function CopyButton({ text, label }: { text: string; label: string }) {
  const [done, setDone] = useState(false);
  const copy = () => {
    const finish = () => { setDone(true); setTimeout(() => setDone(false), 1500); };
    if (navigator.clipboard?.writeText) { navigator.clipboard.writeText(text).then(finish, () => {}); return; }
    const t = document.createElement("textarea");
    t.value = text; document.body.appendChild(t); t.select();
    try { document.execCommand("copy"); finish(); } finally { t.remove(); }
  };
  return <Button size="xs" variant="default" onClick={copy} aria-label={label}>{done ? "Copied" : "Copy"}</Button>;
}

/** The checks as a list, failures first, each with its fix and a copy button. */
function DoctorChecks({ lines }: { lines: Array<{ text: string }> }) {
  const checks = failuresFirst(parseDoctor(lines));
  if (!checks.length) return null;
  return (
    <ul className="dchecks" data-testid="doctor-checks">
      {checks.map((c) => (
        <li key={c.n} className={c.ok ? "dcheck ok" : "dcheck fail"}>
          <div><Pill tone={c.ok ? "ok" : "bad"}>{c.ok ? "ok" : "failed"}</Pill> <b>{c.n} {c.name}</b></div>
          <div className="dmsg">{c.message}</div>
          {c.fix && (
            <div className="dfix">
              <span className="mute">{c.fix.kind === "run" ? "Fix: run this command" : "Fix: do this by hand"}</span>
              <div className="dfixrow">
                <code className="dfixtext">{c.fix.text}</code>
                <CopyButton text={c.fix.text} label={`Copy the fix for check ${c.n}`} />
              </div>
              {c.fix.docs ? <span className="mute">See {c.fix.docs}</span> : null}
            </div>
          )}
        </li>
      ))}
    </ul>
  );
}

export function Doctor() {
  const { doctor: DOC, doctorNote, runDoctor, sel, pm, project, many } = useDash();
  // Only the selected project's result: another project's run is not shown under this one.
  const cur = many ? null : sel === "all" ? project?.slug : sel, mine = DOC.project != null && DOC.project === cur;
  const R = mine ? DOC.result : null, lines = mine ? DOC.lines : [], name = (s: string | null) => (s && pm[s]?.name) || s || "";
  const out = useRef<HTMLDivElement>(null);
  useEffect(() => { const o = out.current; if (o) o.scrollTop = o.scrollHeight; }, [lines.length]);
  const bad = R && (R.stopped || R.exit !== 0);
  const why = R && (R.stopped === "time" ? `Stopped after the ${fmtDur(R.limit_seconds)} time limit` : R.stopped === "server" ? "Stopped because the server stopped" : R.exit === 0 ? "All checks passed" : `${R.failed} check${R.failed === 1 ? "" : "s"} failed`);
  return (
    <Card title="Factory doctor" wide>
      <div className="row">
        <Button onClick={runDoctor} disabled={DOC.running || many} loading={false}>{DOC.running ? "Running…" : "Run doctor"}</Button>
        {many
          ? <Mute>Choose a project above first: the doctor checks one project at a time.</Mute>
          : <Mute>Read-only checks of {name(DOC.running ? DOC.project : sel === "all" ? project?.slug : sel)}'s setup. It reads the Keychain and calls Linear and GitHub.</Mute>}
      </div>
      {doctorNote ? <p className="warn">{doctorNote}</p> : null}
      {DOC.running && !mine && DOC.project
        ? <p className="warn">The doctor is running for {name(DOC.project)}. Another request starts nothing until it ends.</p>
        : DOC.running
        ? <p className="warn">Running for {name(DOC.project)}, <Counting t0={(DOC.started_at || 0) * 1000} pre="started " suf=" ago" />. Another request starts nothing until it ends.</p>
        : R && R.error
          ? <><p><Pill tone="bad">Could not run the doctor</Pill> for {name(DOC.project)}.</p><p className="warn">{R.error}</p></>
          : R ? <p><Pill tone={bad ? "bad" : "ok"}>{why}</Pill> exit {R.exit}, {R.passed} passed, took {fmtDur(R.seconds)}, for {name(DOC.project)}, finished <Counting t0={R.finished_at * 1000} suf=" ago" />.</p> : null}
      {lines.length > 0 && !(R && R.error) && <DoctorChecks lines={lines} />}
      {lines.length > 0 && !(R && R.error) && (
        <div className="docout" ref={out} data-testid="doctor-output">
          {lines.map((l, i) => <div key={i} className={l.level}>{l.text}</div>)}
        </div>
      )}
    </Card>
  );
}

export default function Now() {
  const { data: D, project: P, many, pm } = useDash();
  const L = D.live, q: Any[] = D.board.queue, f: Any[] = D.board.in_flight, a: Any[] = D.board.attention, np = D.board.next_project;
  const rl = D.rate_limit, w = (rl?.unifiedWindows || {}) as Record<string, Any>;
  return (
    <>
      <Kpis />
      <Grid>
        <Card title="Current work" wide>
          {D.registry_problems.map((t: string, i: number) => <p key={i} className="bad"><b>Registry:</b> {t}</p>)}
          {D.problems.map((x: Any, i: number) => <p key={i} className="bad">{many && x.project ? <ProjTag slug={x.project} /> : <b>{x.name}: </b>}{x.text}</p>)}
          {L.status?.state === "backoff" && <p className="warn"><b>Usage-limit back-off</b> until {when(L.status.backoff_until)}. No run starts before then.</p>}
          {L.other && <p className="mute">{L.other.project ? `The shared gate is busy with another project (${L.other.project})` : "The shared gate has been preparing a run, for a project not yet recorded,"} since {when(L.other.started_at)}.</p>}
          {L.runs.length > 1 && <p className="warn"><b>{L.runs.length} runs are live at once.</b> Check that only one gate is installed (see the Config tab).</p>}
          {!L.runs.length
            ? <p className="mute">No run is live. The gate last checked <Ago iso={L.status?.checked_at} />; next check at {clock(L.status?.next_check_at)}.</p>
            : L.runs.map((r: Any, i: number) => <LiveRun key={i} r={r} />)}
        </Card>
        <Card title={<span title={P.statuses.ready_to_implement}>Queue ({q.length})</span>}
          note={D.board.missing ? "No board cache yet." : <>Board cache from <Ago iso={D.board.as_of} />. It refreshes when the gate sees a tracker change.</>}>
          {many && np && pm[np] ? <p className="meta"><span className="proj next">{pm[np].name}</span> <Mute>runs next; the queue is in the order the gate visits the projects</Mute></p> : null}
          {q.length ? <IssueList issues={q} /> : <Empty>Nothing is waiting in {P.statuses.ready_to_implement}.</Empty>}
        </Card>
        <Card title={`In flight (${f.length})`}>{f.length ? <IssueList issues={f} state /> : <Empty>Nothing in progress or review.</Empty>}</Card>
        <Card title={`Needs you (${a.length})`}>{a.length ? <IssueList issues={a} state tone="warn" /> : <Empty tone="ok">Nothing is waiting on you.</Empty>}</Card>
        <Card wide title="Claude plan usage (from the latest run)"
          note={rl ? `As of the last event in ${rl.log}${rl.resetsAt ? `; the window reset time given there is ${when(rl.resetsAt * 1000)}` : ""}. Usage between runs is not visible here.` : undefined}>
          {rl
            ? <div className="meters">{Object.entries(w).map(([k, v]) => (
                <div className="meter" key={k}><span>{k.replace("_", " ")}</span>
                  <Progress value={100 * v.utilization} color={v.utilization > 0.8 ? "var(--bad)" : "var(--accent)"} /><span>{(100 * v.utilization).toFixed(0)}%</span></div>))}</div>
            : <Empty>No rate-limit data in the run logs.</Empty>}
        </Card>
        <Doctor />
      </Grid>
    </>
  );
}
