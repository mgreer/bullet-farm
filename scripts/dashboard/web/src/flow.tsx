import { useEffect, useState, type ReactNode } from "react";
import { NativeSelect, TextInput } from "@mantine/core";
import { Areas, Bars, Lines, Scatter2, type HLine, type Pt } from "./charts";
import { COL, TONE } from "./charts";
import { Card, Empty, ExtLink, Grid, Mute, Pill, SubTitle, Tbl, Paged } from "./common";
import { bySize, sizeColor, SIZES } from "./graphs";
import { Legend } from "./charts";
import { fmtDur, localDay, num, usd, when } from "./format";
import { useDash, type Any } from "./store";

const plural = (n: number, a: string, b: string) => (n === 1 ? a : b);
const hrs = (h: number | null | undefined) => (h == null ? "–" : fmtDur(h * 3600));
const pct = (v: number | null | undefined) => (v == null ? "–" : Math.round(v) + "%");

function presetRange(n: number) {
  const t = new Date(), f = new Date();
  f.setDate(t.getDate() - (n - 1));
  return { from: localDay(f), to: localDay(t) };
}

export default function Flow() {
  const { sel, project: P, epoch } = useDash();
  const [preset, setPreset] = useState("30");
  const [range, setRange] = useState(() => presetRange(30));
  const [F, setF] = useState<Any>(null);
  useEffect(() => {
    let live = true;
    const q = new URLSearchParams({ from: range.from, to: range.to, project: sel });
    fetch("/api/flow?" + q).then((r) => r.json()).then((j) => { if (live) setF(j); }).catch(() => {});
    return () => { live = false; };
  }, [range.from, range.to, sel, epoch]);
  const onPreset = (v: string) => { setPreset(v); if (v) setRange(presetRange(+v)); };
  const controls = (
    <div className="row">
      <TextInput type="date" label="From" value={range.from} onChange={(e) => { setPreset(""); setRange({ ...range, from: e.currentTarget.value }); }} />
      <TextInput type="date" label="To" value={range.to} onChange={(e) => { setPreset(""); setRange({ ...range, to: e.currentTarget.value }); }} />
      <NativeSelect aria-label="range" label="Range" value={preset} onChange={(e) => onPreset(e.currentTarget.value)}
        data={[{ value: "7", label: "last 7 days" }, { value: "30", label: "last 30 days" }, { value: "90", label: "last 90 days" }, { value: "", label: "custom" }]} />
      {F && !F.needs_project && !F.error && <Mute>{F.history_missing ? "No history cache yet: the board sync writes it on its next run." : `${F.issues_with_history} issues with history`}</Mute>}
    </div>
  );
  if (!F) return <>{controls}<Empty>Loading…</Empty></>;
  if (F.needs_project) return <>{controls}<Card wide><p>The Flow tab covers one project at a time: its states and history. Choose a project in the selector at the top.</p></Card></>;
  if (F.error) return <>{controls}<Card wide><p className="bad">{F.error}</p></Card></>;

  const few = (s: Any) => s.too_little ? <p className="warn">Too little data: {s.n} {plural(s.n, "issue", "issues")}, and a percentile needs at least 5.</p> : null;
  const pctLines = (s: Any): HLine[] => s.too_little ? [] : [{ y: s.p50, name: "50th percentile", color: TONE.ok }, { y: s.p85, name: "85th percentile", color: TONE.warn }];
  const stat = (s: Any, fmt: (v: number) => string) => (
    <><p className="meta"><span>{s.n} {plural(s.n, "issue", "issues")}</span>{!s.too_little && <><span className="ok">50th: <b>{fmt(s.p50)}</b></span><span className="warn">85th: <b>{fmt(s.p85)}</b></span></>}</p>{few(s)}</>
  );
  const pts = (a: Any[], fmt: (v: number) => string): Array<Pt & { size?: string }> => a.map((c) => ({ x: Date.parse(c.done_at), y: c.hours, tip: `${c.key} ${fmt(c.hours)}h — ${c.title}`, url: c.url, size: c.size, color: sizeColor(c.size) }));
  const dayFmt = (ms: number) => localDay(ms).slice(5), tick = (d: string) => d.slice(5);
  const n1 = (v: number) => String(+v.toFixed(1));
  const C = F.cfd, ST = F.state_time, sts: string[] = ST.order;
  const it = (r: Any): ReactNode => <span key="i"><ExtLink text={r.key} url={r.url} /> {r.title}</span>;
  const itemTable = (rows: Any[], head: Array<{ h: ReactNode; n?: boolean }>, cells: Array<(r: Any) => ReactNode>) =>
    rows.length ? <Paged items={rows}>{(s) => <Tbl head={head} rows={s.map((r: Any) => cells.map((f) => f(r)))} />}</Paged> : <Empty>None in this range.</Empty>;
  const waitRows = Object.entries(F.waiting.by_state) as Array<[string, Any]>;
  const pm = (x: Any) => (x.too_little ? "too little data" : hrs(x.p50)), p8 = (x: Any) => (x.too_little ? "too little data" : hrs(x.p85));
  const lead = pts(F.lead.points, n1), cyc = pts(F.cycle.points, n1);
  const aging = F.aging, p85 = aging.p85_cycle_hours;
  return (
    <>
      {controls}
      <Grid>
        <Card wide title="Cumulative flow, issues per state"
          note={`End of each day, from the cached state history.${F.issues_without_history ? ` ${F.issues_without_history} ${plural(F.issues_without_history, "issue has", "issues have")} no history yet and ${plural(F.issues_without_history, "is", "are")} left out.` : ""}`}>
          <Areas rows={C.days.map((d: Any) => ({ cat: tick(d.day), ...Object.fromEntries(C.states.map((s: string) => [s, d.counts[s] || 0])) }))}
            series={C.states.map((s: string, j: number) => ({ name: s, color: COL[j % COL.length] }))} />
        </Card>
        <Card title="Lead time: created to Done (hours)" note="Issues done in the range, by completion date. Dashed lines: 50th and 85th percentile.">
          <Scatter2 points={lead} groups={bySize(lead)} xFmt={dayFmt} hlines={pctLines(F.lead)} />
          {lead.length > 0 && <Legend items={SIZES.map(([name, color]) => ({ name, color }))} />}
          {stat(F.lead, hrs)}
        </Card>
        <Card title="Cycle time: first In Progress to Done (hours)" note="Every issue done in the range that has history.">
          <Scatter2 points={cyc} groups={bySize(cyc)} xFmt={dayFmt} hlines={pctLines(F.cycle)} />
          {cyc.length > 0 && <Legend items={SIZES.map(([name, color]) => ({ name, color }))} />}
          {stat(F.cycle, hrs)}
          {F.cycle.missing ? <p className="note">{F.cycle.missing} done {plural(F.cycle.missing, "issue", "issues")} never reached In Progress or In Review and {plural(F.cycle.missing, "is", "are")} left out.</p> : null}
        </Card>
        <Card wide title="Time in each state" note="Issues done in the range, from creation to Done.">
          <Tbl head={[{ h: "State" }, { h: "Issues", n: true }, { h: "Median", n: true }, { h: "85th", n: true }]}
            rows={sts.map((s) => { const x = ST.by_state[s]; return [s, x.n, pm(x), p8(x)]; })} />
        </Card>
        <Card wide title="Time in each state, per issue" note={ST.per_issue.length > 40 ? "The 40 most recent." : ""}>
          {itemTable(ST.per_issue.slice().reverse().slice(0, 40), [{ h: "Issue" }, ...sts.map((s) => ({ h: s, n: true }))], [it, ...sts.map((s) => (r: Any) => (r.hours[s] == null ? "" : hrs(r.hours[s])))])}
        </Card>
        <Card title="Flow efficiency: agent run time / cycle time" note="Run time is wall time from runs.jsonl.">
          <Scatter2 points={F.efficiency.points.map((e: Any) => ({ x: Date.parse(e.done_at), y: e.percent, tip: `${e.key} ${Math.round(e.percent)}% — ${hrs(e.agent_hours)} of ${hrs(e.cycle_hours)} — ${e.title}`, url: e.url }))} xFmt={dayFmt} yFmt={pct} hlines={pctLines(F.efficiency)} />
          {stat(F.efficiency, pct)}
          {F.efficiency.skipped ? <p className="note">{F.efficiency.skipped} {plural(F.efficiency.skipped, "issue has", "issues have")} no run record and {plural(F.efficiency.skipped, "is", "are")} left out.</p> : null}
        </Card>
        <Card title="Work in progress per day" note="At the end of each day.">
          <Lines rows={F.wip.map((d: Any) => ({ cat: tick(d.day), "In Progress + In Review": d.count }))} series={[{ name: "In Progress + In Review", color: COL[0] }]} />
        </Card>
        <Card title="Age of open issues" note="Time since first In Progress.">
          {p85 == null ? <p className="warn">No 85th percentile cycle time for this range (too little data), so no issue is flagged.</p> : <p className="meta"><span className="warn">85th percentile cycle time: <b>{hrs(p85)}</b></span></p>}
          {itemTable(aging.issues, [{ h: "Issue" }, { h: "State" }, { h: "Age", n: true }], [it, (r) => r.state, (r) => <>{hrs(r.age_hours)}{p85 != null && r.age_hours > p85 ? <> <Pill tone="warn">over</Pill></> : null}</>])}
        </Card>
        <Card title="Throughput per week" note="Issues done, by the Monday that starts the week.">
          <Bars rows={F.throughput.map((w: Any) => ({ cat: tick(w.week), done: w.done }))} series={[{ name: "done", color: COL[0] }]} />
        </Card>
        <Card wide title="Waiting on you" note="Needs action, Ready, and Spec with a question, within the range.">
          {waitRows.length ? <Tbl head={[{ h: "State" }, { h: "Visits", n: true }, { h: "Total", n: true }, { h: "Median", n: true }, { h: "85th", n: true }]}
            rows={waitRows.map(([s, x]) => [s, x.n, hrs(x.total_hours), pm(x), p8(x)])} /> : <Empty>No data yet.</Empty>}
          <SubTitle>Issues</SubTitle>
          {itemTable(F.waiting.rows, [{ h: "Issue" }, { h: "State" }, { h: "Time", n: true }], [it, (r) => <>{r.state}{r.open ? <> <Pill tone="warn">waiting now</Pill></> : null}</>, (r) => hrs(r.hours)])}
        </Card>
        <Card wide title="Rework">
          <SubTitle>Sent back to {P.statuses.ready_to_implement} ({F.rework.sent_back.length})</SubTitle>
          {itemTable(F.rework.sent_back, [{ h: "Issue" }, { h: "From" }, { h: "When" }], [it, (r) => r.from, (r) => when(r.at)])}
          <SubTitle>Parked in {P.statuses.needs_action} ({F.rework.parked.length})</SubTitle>
          {itemTable(F.rework.parked, [{ h: "Issue" }, { h: "From" }, { h: "When" }], [it, (r) => r.from, (r) => when(r.at)])}
          <SubTitle>Run more than once ({F.rework.rerun.length})</SubTitle>
          {itemTable(F.rework.rerun, [{ h: "Issue" }, { h: "Runs", n: true }], [it, (r) => r.runs])}
        </Card>
        <Card wide title="Cost and run time per finished issue, by size" note="Issues done in the range; a run that did several issues splits its cost and time evenly.">
          {F.cost_by_size.length ? <Tbl head={[{ h: "Size" }, { h: "Issues", n: true }, { h: "Mean cost", n: true }, { h: "Median cost", n: true }, { h: "Mean run time", n: true }, { h: "Median run time", n: true }]}
            rows={F.cost_by_size.map((x: Any) => [<Pill key="s">{x.size}</Pill>, <span key="n">{x.issues}{x.no_runs ? <Mute> ({x.no_runs} without runs)</Mute> : null}</span>,
              x.cost_mean == null ? "–" : usd(x.cost_mean), x.cost_median == null ? "–" : usd(x.cost_median), x.seconds_mean == null ? "–" : fmtDur(x.seconds_mean), x.seconds_median == null ? "–" : fmtDur(x.seconds_median)])} /> : <Empty>No data yet.</Empty>}
        </Card>
      </Grid>
    </>
  );
}
void num;
