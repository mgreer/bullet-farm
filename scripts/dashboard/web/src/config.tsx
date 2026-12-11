import { useEffect, useState, type ReactNode } from "react";
import { Tabs } from "@mantine/core";
import { Card, ExtLink, Grid, Mute, Tbl, Tone } from "./common";
import { when } from "./format";
import { useDash, type Any } from "./store";
import { Field, SaveBar, isDirty, valueOf } from "./configedit";
import { validate, type Edit } from "./validate";

const loaded = (v: boolean | null | undefined) => v == null ? <Mute>unknown</Mute> : v ? <Tone tone="ok">loaded</Tone> : <Tone tone="bad">not loaded</Tone>;
const fol = (f: Any) => f ? <>{f.path}{f.exists ? "" : <> <Tone tone="bad">(does not exist)</Tone></>}</> : <Mute>not set</Mute>;
const mapOf = (m: Record<string, unknown>) => {
  const e = Object.entries(m);
  return e.length ? e.map(([k, v], i) => <span key={k} className="nw">{i > 0 && " · "}<Mute>{k}</Mute> {String(v)}</span>) : <Mute>none</Mute>;
};
/** One option's value: on or off for a switch, a list on one line, a map as name and value pairs. */
const show = (v: unknown): ReactNode =>
  v == null || v === "" ? <Mute>not set</Mute>
    : typeof v === "boolean" ? <Tone tone={v ? "ok" : "mute"}>{v ? "on" : "off"}</Tone>
    : Array.isArray(v) ? (v.length ? v.join(", ") : <Mute>none</Mute>)
    : typeof v === "object" ? mapOf(v as Record<string, unknown>)
    : String(v);
const SOURCES: Record<string, string> = { file: "set in the file", default: "default", models: "from the models file" };
/** The chosen tab is in the address: #config/<tab>. */
const subFromHash = (ids: string[]) => { const [t, s] = location.hash.slice(1).split("/"); return t === "config" && ids.includes(s) ? s : ids[0]; };
/** Name and value rows; the value column wraps, so long paths never push the page sideways. */
const KV = ({ rows }: { rows: Array<[string, ReactNode] | false | null>; }) => (
  <dl className="kv">{rows.filter((r): r is [string, ReactNode] => !!r).map(([k, v]) => <div key={k}><dt>{k}</dt><dd>{v}</dd></div>)}</dl>
);

/** The project chosen in the header: its options in tabs, one option per row. */
function Project({ projects, slug, reload }: { projects: Any[]; slug: string; reload: () => void }) {
  const ids: string[] = (projects[0]?.tabs || []).map((t: Any) => t.id), idKey = ids.join();
  const [tab, setTab] = useState(() => subFromHash(ids));
  useEffect(() => {
    const f = () => setTab(subFromHash(idKey.split(",")));
    addEventListener("hashchange", f);
    return () => removeEventListener("hashchange", f);
  }, [idKey]);
  const p = projects.find((x) => x.slug === slug) || projects[0];
  // What has been typed and not saved yet, by key. Each tab saves its own rows; the parent keys this by project, so a project change starts over.
  const [drafts, setDrafts] = useState<Record<string, unknown>>({});
  if (!p) return null;
  const c = p.config, f = p.folders;
  const note = c.file_problem ? <Tone tone="bad">{c.file_problem}</Tone>
    : c.differs ? <span className="warn">The file on disk differs from the config the gate last read{c.differing_keys.length ? ` (${c.differing_keys.join(", ")})` : ""}. The gate reads it again on its next tick.</span>
    : c.gate_read_at ? <Tone tone="ok">The file on disk matches what the gate last read.</Tone> : <Mute>The gate has not read it yet.</Mute>;
  const rows: Any[] = p.options.filter((o: Any) => o.tab === tab);
  const editable = rows.filter((o) => o.edit?.mode === "edit");
  const errorOf = (e: Edit) => ((e.key as string) in drafts ? validate(e, drafts[e.key as string]) : null);
  const items = Array.from(new Map(editable.filter((o) => isDirty(o.edit, drafts)).map((o) => [o.edit.key, {
    key: o.edit.key as string, file: o.edit.file as "factory" | "models", name: o.name as string, old: o.edit.current, value: drafts[o.edit.key as string] }])).values());
  const invalid = editable.some((o) => isDirty(o.edit, drafts) && errorOf(o.edit));
  const readonly: string[] = [p.edit?.factory?.reason, rows.some((o) => o.edit?.file === "models") ? p.edit?.models?.reason : null].filter(Boolean);
  return (
    <Card wide title={<>{p.name} <Mute>{p.slug}</Mute></>}>
      {p.problems.map((x: string, i: number) => <div key={i} className="warnbox">{x}</div>)}
      {readonly.map((x, i) => <div key={"ro" + i} className="warnbox">Read-only here: {x}</div>)}
      <Tabs value={tab} onChange={(v) => { if (v) { setTab(v); location.hash = "config/" + v; } }}>
        <Tabs.List className="cfgtabs" aria-label="config tabs">
          {p.tabs.map((t: Any) => <Tabs.Tab key={t.id} value={t.id} className="tabbtn" style={t.id === "key" ? { fontWeight: 700 } : undefined}>{t.name}</Tabs.Tab>)}
        </Tabs.List>
      </Tabs>
      <div className="opts" role="list">
        {rows.map((o) => (
          <div key={o.key} role="listitem" className={"opt" + (o.bold ? " optbold" : "")}>
            <div className="optname">{o.name}<code>{o.key}</code></div>
            <div className="optval">
              {o.edit?.mode === "edit"
                ? <Field name={o.name} e={o.edit} project={p.slug} value={valueOf(o.edit, drafts)} error={isDirty(o.edit, drafts) ? errorOf(o.edit) : null}
                    onChange={(v) => setDrafts((d) => ({ ...d, [o.edit.key]: v }))} />
                : show(o.value)}
            </div>
            <div className="optsrc mute">
              {SOURCES[o.source] || o.source}
              {o.edit?.mode === "locked" && <div className="locked">Locked: {o.edit.reason}</div>}
              {o.edit?.mode === "edit" && o.edit.reinstall && <div>Needs a reinstall to take effect.</div>}
            </div>
          </div>
        ))}
        {!rows.length && <Mute>Nothing here yet.</Mute>}
      </div>
      {editable.length > 0 && (
        <SaveBar key={p.slug + tab} p={p} items={items} invalid={invalid} reload={reload}
          clear={(keys) => setDrafts((d) => Object.fromEntries(Object.entries(d).filter(([k]) => !keys.includes(k))))} />
      )}
      {tab === "paths" && (
        <KV rows={[
          ["Repository folder", fol(p.repo)],
          ["GitHub repository", p.github ? <ExtLink text={p.github} url={"https://github.com/" + p.github} /> : <Mute>–</Mute>],
          ["Config file", <>{c.file}<br /><Mute>read from {c.read_from}</Mute></>],
          ["Shown here", <>{c.shown}{c.gate_read_at ? <Mute> (read {when(c.gate_read_at)})</Mute> : null}<br />{note}</>],
          ["State folder", fol(f.state)], ["Log folder", fol(f.log)], ["Shared log folder", f.shared_log ? fol(f.shared_log) : <Mute>–</Mute>],
          ["launchd jobs", <>{p.launchd.jobs.map((j: Any) => <div key={j.label}>{j.label} {loaded(j.loaded)}</div>)}{p.launchd.gates.map((g: string) => <div key={g}>{g} <Mute>(gate)</Mute></div>)}</>],
        ]} />
      )}
    </Card>
  );
}

export default function Config() {
  const { epoch, pm, many, project } = useDash();
  const [C, setC] = useState<Any>(null);
  const [again, setAgain] = useState(0);
  useEffect(() => {
    let live = true;
    fetch("/api/config").then((r) => r.json()).then((j) => { if (live) setC(j); }).catch(() => {});
    return () => { live = false; };
  }, [epoch, again]);
  if (!C) return <Mute>Loading…</Mute>;
  const F = C.factory, warns: Array<{ text: string }> = [...F.registry_problems.map((t: string) => ({ text: t })), ...C.warnings];
  const lock = F.run_lock.held
    ? F.run_lock.runs.map((r: Any, i: number) => <span key={i} className="warn">{i > 0 && "; "}held by {r.name || r.project || "a project being prepared"} since {when(r.started_at)}</span>)
    : <Tone tone="ok">free</Tone>;
  const jobs = F.gate_jobs.length
    ? <Tbl head={[{ h: "Job" }, { h: "State" }, { h: "Folder" }, { h: "Serves" }]}
        rows={F.gate_jobs.map((j: Any) => [<span key="l" className="nw">{j.label}</span>, loaded(j.loaded), <span key="d">{j.dir}{j.registry ? "" : <Mute> (no registry)</Mute>}</span>, j.serves.join(", ") || <Mute>none of these projects</Mute>])} />
    : <Mute>none found in ~/Library/LaunchAgents</Mute>;
  return (
    <Grid>
      {warns.length > 0 && <Card title="Warnings" wide>{warns.map((w, i) => <div key={i} className="warnbox">{w.text}</div>)}</Card>}
      <Card title="Factory" wide>
        <KV rows={[
          ["Projects", <>{F.project_count} <Mute>({F.mode === "registry" ? "from the registry" : "one project, no registry"})</Mute></>],
          ["Factory folder", F.factory_dir],
          ["Registry file", F.registry_file || <Mute>none</Mute>],
          ["Shared log folder", F.shared_log_dir || <Mute>not set (no registry)</Mute>],
          ["Gate jobs", jobs],
          ["Tick interval", F.tick_seconds ? `${F.tick_seconds} seconds` : "–"],
          ["Run lock", lock],
          ["Usage-limit back-off", F.backoff.active ? <span className="warn">until {when(F.backoff.until)}</span> : <Tone tone="ok">not active</Tone>],
          ["Next project in turn", F.next_project ? (pm[F.next_project] || {}).name || F.next_project : <Mute>–</Mute>],
          ["Dashboard address", F.dashboard_address],
        ]} />
      </Card>
      {many
        ? <Card title="Project options" wide><Mute>Choose a project above to see and change its options.</Mute></Card>
        : <Project key={project.slug} projects={C.projects} slug={project.slug} reload={() => setAgain((n) => n + 1)} />}
    </Grid>
  );
}
