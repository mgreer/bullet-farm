import { useState } from "react";
import { NativeSelect, TextInput } from "@mantine/core";
import { Bars, HBars, TONE } from "./charts";
import { Card, Empty, Grid, Linkified, LogLink, Mute, Paged, Pill, ProjTag, IssueLink } from "./common";
import { IssueList } from "./now";
import { fmtDur, when } from "./format";
import { useDash, type Any } from "./store";

export default function Errors() {
  const { data: D, many } = useDash();
  const [sev, setSev] = useState(""), [q, setQ] = useState("");
  const g: Any[] = D.gate, a: Any[] = D.board.attention, days: Any[] = D.series.days;
  const kinds: Record<string, number> = {};
  g.filter((e) => e.sev !== "info").forEach((e) => { kinds[e.kind || "other"] = (kinds[e.kind || "other"] || 0) + 1; });
  const failed: Any[] = D.runs.filter((r: Any) => r.exit != null && r.exit !== 0);
  const needle = q.toLowerCase();
  const rows = g.filter((e) => (sev === "error" ? e.sev === "error" : sev === "sleep" ? e.kind === "sleep" : e.sev !== "info"))
    .filter((e) => !needle || e.msg.toLowerCase().includes(needle)).slice(-200).reverse();
  return (
    <Grid>
      <Card title="Issues needing you" wide>{a.length ? <IssueList issues={a} state tone="warn" /> : <Empty tone="ok">No issue needs you.</Empty>}</Card>
      <Card title="Problems per day">
        <Bars rows={days.map((d) => ({ cat: d.day.slice(5), errors: d.errors, warnings: d.warnings }))}
          series={[{ name: "errors", color: TONE.bad }, { name: "warnings", color: TONE.warn }]} />
      </Card>
      <Card title="By kind" note={`${failed.length} of ${D.runs.length} runs ended with a non-zero exit.`}>
        <HBars rows={Object.entries(kinds).sort((x, y) => y[1] - x[1]).slice(0, 12).map(([k, v]) => ({ label: k, val: v }))} />
      </Card>
      <Card title="Failed runs" wide>
        {failed.length ? (
          <Paged items={failed.slice(-50).reverse()}>{(shown) => (
            <ul className="list">{shown.map((r: Any, i: number) => (
              <li className="event" key={i}>
                <time>{when(r.ended_at)}</time>
                <div><Pill tone="bad">exit {r.exit}</Pill></div>
                <div><ProjTag slug={r.project} />
                  {(r.issues || []).length ? (r.issues as string[]).map((k, j) => <span key={k}>{j > 0 && ", "}<IssueLink k={k} slug={r.project} /></span>) : r.kind || "run"}
                  {" · "}{fmtDur(r.wall_seconds)}{r.log ? <> · <LogLink text="run log" name={r.log} /></> : null}</div>
              </li>))}</ul>)}</Paged>
        ) : <Empty tone="ok">No run has failed.</Empty>}
      </Card>
      <Card title="Events" wide>
        <div className="row">
          <NativeSelect aria-label="severity" value={sev} onChange={(e) => setSev(e.currentTarget.value)}
            data={[{ value: "", label: "errors and warnings" }, { value: "error", label: "errors only" }, { value: "sleep", label: "sleep gaps" }]} />
          <TextInput placeholder="filter text" aria-label="filter events" value={q} onChange={(e) => setQ(e.currentTarget.value)} />
        </div>
        {rows.length ? (
          <Paged items={rows}>{(shown) => (
            <ul className="list">{shown.map((e: Any, i: number) => (
              <li className="event" key={i}>
                <time>{when(e.t)}</time>
                <div><Pill tone={e.sev === "error" ? "bad" : e.sev === "warn" ? "warn" : "mute"}>{e.kind || e.sev}</Pill></div>
                <div>{e.project ? <ProjTag slug={e.project} /> : many ? <ProjTag force="Mac" /> : null}<Linkified text={e.msg} slug={e.project} />{e.source ? <> <Mute>(shared gate)</Mute></> : null}</div>
              </li>))}</ul>)}</Paged>
        ) : <Empty>No matching events.</Empty>}
      </Card>
    </Grid>
  );
}
