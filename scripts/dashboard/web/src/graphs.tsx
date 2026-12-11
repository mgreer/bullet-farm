import { useState } from "react";
import { Progress, NativeSelect } from "@mantine/core";
import { Bars, COL, TONE, HBars, Legend, Lines, Scatter2, type Pt } from "./charts";
import { Card, Empty, ExtLink, Grid, ProjTag, Tbl } from "./common";
import { fmtDur, fmtTok, localDay, num, short, usd } from "./format";
import { useDash, type Any } from "./store";

export const SIZES: Array<[string, string]> = [["S", COL[0]], ["M", COL[3]], ["L", COL[1]], ["no size", COL[5]]];
export const sizeColor = (k: string) => (SIZES.find((s) => s[0] === k) || SIZES[3])[1];
export const bySize = (pts: Array<Pt & { size?: string }>) => {
  const key = (p: { size?: string }) => (p.size && ["S", "M", "L"].includes(p.size) ? p.size : "no size");
  return SIZES.map(([name, color]) => ({ name, color, points: pts.filter((p) => key(p) === name) })).filter((g) => g.points.length);
};

/** Ranked issues: key (linked), a bar and the value. */
function RankList({ rows, fmt }: { rows: Any[]; fmt: (v: number) => string }) {
  if (!rows.length) return <Empty>No data yet.</Empty>;
  const mx = Math.max(...rows.map((r) => r.val), 1e-9);
  return <Tbl head={[{ h: "Issue" }, { h: "" }, { h: "", n: true }]}
    rows={rows.map((r) => [<span key="k" className="nw"><ProjTag slug={r.project} /><ExtLink text={r.key} url={r.url} /></span>,
      <Progress key="b" value={(100 * r.val) / mx} style={{ minWidth: 60 }} />, fmt(r.val)])} />;
}

export default function Graphs() {
  const { data: D, many } = useDash();
  const [split, setSplit] = useState("model");
  const S = D.series, days: Any[] = S.days, dl = days.map((d) => d.day.slice(5)), runs: Any[] = D.runs;
  const models = [...new Set<string>(S.models.map((m: Any) => m.model))];
  const runKey = (r: Any) => (r.issues || [])[0] || r.kind || "run";
  const rk = runs.map(runKey);
  const cache = (r: Any) => { // summed over models: the run's top-level usage leaves subagents out
    const u: Any[] = r.by_model ? Object.values(r.by_model) : [r], sum = (k: string) => u.reduce((a, m) => a + (m[k] || 0), 0);
    const t = sum("input_tokens") + sum("cache_read_tokens") + sum("cache_creation_tokens");
    return t ? (100 * sum("cache_read_tokens")) / t : null;
  };
  const busy = days.map((d) => Math.min(24, d.busy_seconds / 3600));
  const byProj = split === "project" && many, projs: Any[] = D.projects.filter((p: Any) => days.some((d) => d.by_project[p.slug]));
  // stacked series: names are the columns of each row
  const stacks = (f: string, fm: string) => {
    const names = byProj ? projs.map((p) => p.name) : models.map(short);
    const rows = days.map((d, i) => {
      const row: Record<string, string | number> = { cat: dl[i] };
      if (byProj) projs.forEach((p) => { row[p.name] = d.by_project[p.slug]?.[f] || 0; });
      else models.forEach((m) => { row[short(m)] = d.by_model[m]?.[fm] || 0; });
      return row;
    });
    return { rows, series: names.map((n, j) => ({ name: n, color: COL[j % COL.length] })) };
  };
  const cost = stacks("cost", "cost"), tok = stacks("output_tokens", "output_tokens"), done = stacks("done", "done");
  const perIssue = (key: string) => S.issue_cost.slice().sort((a: Any, b: Any) => b[key] - a[key]).slice(0, 10).map((e: Any) => ({ key: e.key, url: e.url, project: e.project, val: e[key] }));
  const cycles: Array<Pt & { size?: string }> = S.cycles.map((c: Any) => ({ x: Date.parse(c.done_at), y: c.hours, tip: `${c.key} ${c.hours}h — ${c.title}`, url: c.url, size: c.size, color: sizeColor(c.size) }));
  const costTime: Pt[] = runs.filter((r) => r.cost_usd != null && r.wall_seconds).map((r) => ({ x: r.wall_seconds / 60, y: r.cost_usd, tip: `${(r.issues || []).join(", ")} ${usd(r.cost_usd)} in ${fmtDur(r.wall_seconds)}`, color: r.exit === 0 ? COL[0] : TONE.bad }));
  const dayOf = (ms: number) => localDay(ms).slice(5);
  const mix: Array<[string, (m: Any) => string | number]> = [["Runs", (m) => m.runs], ["Cost", (m) => usd(m.cost)], ["Output tokens", (m) => fmtTok(m.output_tokens)], ["New input tokens", (m) => fmtTok(m.input_tokens + m.cache_creation_tokens)], ["Cache read tokens", (m) => fmtTok(m.cache_read_tokens)]];
  const label = byProj ? "project" : "model";
  return (
    <>
      {many && (
        <div className="row"><NativeSelect label="Split cost, tokens and done issues by" value={split} onChange={(e) => setSplit(e.currentTarget.value)}
          data={[{ value: "model", label: "model" }, { value: "project", label: "project" }]} /></div>
      )}
      <Grid>
        <Card title={`Cost per day, by ${label}`} note="API-equivalent cost reported by each run."><Bars rows={cost.rows} series={cost.series} fmt={(v) => "$" + num(v)} /></Card>
        <Card title={`Output tokens per day, by ${label}`}><Bars rows={tok.rows} series={tok.series} fmt={fmtTok} /></Card>
        <Card title="Model mix">
          {S.models.length ? <Tbl head={[{ h: "" }, ...S.models.map((m: Any) => ({ h: short(m.model), n: true }))]} rows={mix.map(([n, f]) => [n, ...S.models.map((m: Any) => f(m))])} /> : <Empty>No data yet.</Empty>}
        </Card>
        <Card title="Time spent per run (minutes)" note="Red bars ended with a non-zero exit.">
          <Bars rows={runs.map((r, i) => ({ cat: rk[i], ok: r.exit === 0 ? (r.wall_seconds || 0) / 60 : 0, failed: r.exit === 0 ? 0 : (r.wall_seconds || 0) / 60 }))}
            series={[{ name: "ok", color: COL[0] }, { name: "failed", color: TONE.bad }]} fmt={num} />
        </Card>
        <Card title="Busy and asleep per day (hours)" note="The gate logs a gap when its ticks stop.">
          <Bars rows={days.map((d, i) => ({ cat: dl[i], "agents running": busy[i], "Mac asleep or gate off": Math.min(24 - busy[i], d.sleep_minutes / 60) }))}
            series={[{ name: "agents running", color: COL[0] }, { name: "Mac asleep or gate off", color: COL[1] }]} fmt={num} yMax={24} yTicks={[0, 6, 12, 18, 24]} />
        </Card>
        <Card title="Cost per issue" note="A run that did several issues splits its cost and time evenly between them."><RankList rows={perIssue("cost")} fmt={usd} /></Card>
        <Card title="Time per issue"><RankList rows={perIssue("seconds")} fmt={fmtDur} /></Card>
        <Card title="Cycle time: first claim to Done (hours)"
          note={<>From the first run or claim, by completion date. Includes waiting for review and merge.{S.cycles_unplotted ? ` ${S.cycles_unplotted} done issues have no recorded start and are left out.` : ""}</>}>
          <Scatter2 points={cycles} groups={bySize(cycles)} xFmt={dayOf} />
          {cycles.length > 0 && <Legend items={SIZES.map(([name, color]) => ({ name, color }))} />}
        </Card>
        <Card title="Throughput: issues done per day" note="From the board cache, by completion date.">
          <Bars rows={byProj ? done.rows : days.map((d, i) => ({ cat: dl[i], done: d.done }))} series={byProj ? done.series : [{ name: "done", color: COL[0] }]} />
        </Card>
        <Card title="Cache hit rate per run (%)" note="A falling line means more tokens are billed at the full input price.">
          <Lines rows={runs.map((r, i) => ({ cat: rk[i], "cache read share of input": cache(r) }))} series={[{ name: "cache read share of input", color: COL[0] }]} fmt={(v) => Math.round(v) + "%"} yMax={100} />
        </Card>
        <Card title="Cost against run time (minutes)" note="Each dot is a run. Dots high on the left cost a lot for the time they took.">
          <Scatter2 points={costTime} xZero xFmt={(v) => num(v)} yFmt={(v) => "$" + num(v)} />
        </Card>
        <Card title="Issues by state" note="The Flow tab has the state history: cumulative flow, lead and cycle time, and more.">
          <HBars rows={Object.entries(D.board.states as Record<string, number>).sort((a, b) => b[1] - a[1]).map(([k, v]) => ({ label: k, val: v }))} />
        </Card>
      </Grid>
    </>
  );
}
