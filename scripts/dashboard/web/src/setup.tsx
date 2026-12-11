// The setup page (BUL-75): prerequisites, a project folder, a form filled from detection, the Linear connection, the config and
// the files init will add, then a run of `factory init` and the doctor. It never takes a secret: a missing key comes with the
// command to run in a terminal. Setup works only at the factory Mac; on a phone this page is for viewing.
import { useCallback, useEffect, useRef, useState } from "react";
import { Button, NativeSelect, TextInput } from "@mantine/core";
import { Card, Grid, Mute, Pill, Tone } from "./common";
import { useDash, type Any } from "./store";

const LOCAL_HOSTS = ["127.0.0.1", "localhost", "[::1]", "::1", "bulletfarm.localhost"];
const isLocal = () => LOCAL_HOSTS.includes(location.hostname);

type Values = Record<string, string>;
const FIELDS: Array<[string, string, string?]> = [
  ["name", "Project name"], ["slug", "Slug", "Short, lower case. Names the Keychain items and the state folder."],
  ["github", "GitHub repo", "owner/name"], ["default_branch", "Default branch"],
  ["team_key", "Linear team key", "The letters before the dash in your issue numbers."],
  ["branch_prefix", "Branch prefix"], ["owner", "Owner name", "Your full name, as in Linear."],
  ["install", "Install command", "Optional. Leave empty if there is none."], ["test", "Test command", "Optional."], ["lint", "Lint command", "Optional."],
];

const Cmd = ({ text }: { text: string }) => (
  <div className="dfixrow"><code className="dfixtext">{text}</code>
    <Button size="xs" variant="default" onClick={() => void navigator.clipboard?.writeText(text)}>Copy</Button></div>
);

function Prereqs({ items, reload }: { items: Any[] | null; reload: () => void }) {
  return (
    <Card wide title="1. Prerequisites">
      {!items ? <Mute>Checking…</Mute> : (
        <ul className="dchecks">
          {items.map((p) => (
            <li key={p.name} className={"dcheck" + (p.ok || p.optional ? "" : " fail")}>
              <div>{p.ok || p.optional ? <Tone tone="ok">ok</Tone> : <Tone tone="bad">missing</Tone>} <b>{p.name}</b> <Mute>{p.detail}</Mute></div>
              {p.fix && <div className="dfix"><Cmd text={p.fix} /></div>}
            </li>
          ))}
        </ul>
      )}
      <div className="savebtns"><Button size="xs" variant="default" mt="sm" onClick={reload}>Check again</Button></div>
    </Card>
  );
}

function Picker({ start, onPick, onClose }: { start: string; onPick: (p: string) => void; onClose: () => void }) {
  const { askConfig } = useDash();
  const [dir, setDir] = useState(start);
  const [r, setR] = useState<Any>(null);
  useEffect(() => {
    let live = true;
    setR(null);
    void askConfig("setup_browse", { path: dir }).then((x) => { if (live) setR(x); });
    return () => { live = false; };
  }, [dir, askConfig]);
  return (
    <div className="picker" role="group" aria-label="choose a folder">
      <div className="pickhead">
        <Button size="xs" variant="default" disabled={!r?.parent} onClick={() => setDir(r.parent)}>Up</Button>
        {r?.ok && <Button size="xs" onClick={() => onPick(r.path)}>Use this folder</Button>}
        <Button size="xs" variant="subtle" onClick={onClose}>Close</Button>
        <code>{r?.path || dir}</code>
      </div>
      {r && !r.ok && <div className="fielderr">{r.problems?.[0]}</div>}
      {r?.ok && (
        <ul className="pickl">
          {r.dirs.map((d: Any) => (
            <li key={d.name}><button type="button" className="linkbtn" onClick={() => setDir(`${r.path}/${d.name}`)}>{d.name}/{d.git ? " (git)" : ""}</button></li>
          ))}
          {r.dirs.length === 0 && <li><Mute>no folders here</Mute></li>}
        </ul>
      )}
    </div>
  );
}

// The app credentials, or an older install's personal key with a hand-fetched app token, are enough to read the board.
function linearReady(L: Any): boolean {
  return Boolean(L?.credentials?.found || (L?.read_key?.found && L?.app_key?.found));
}

function Linear({ L }: { L: Any }) {
  const row = (label: string, k: Any, why: string) => (
    <div className="dcheck" key={label}>
      <div>{k.found ? <Tone tone="ok">connected</Tone> : <Tone tone="bad">not connected</Tone>} <b>{label}</b> <Mute>Keychain item {k.service}. {why}</Mute></div>
      {!k.found && <div className="dfix"><Mute>Run this in a terminal and paste the key when asked (it is never typed into this page):</Mute><Cmd text={k.command} /></div>}
    </div>
  );
  const hasApp = linearReady(L);
  return (
    <Card wide title="3. Linear connection" note="The page only checks that each Keychain item exists. The keys are never shown, typed or sent here.">
      <div className="dchecks">
        {row("App credentials", { ...L.credentials, found: hasApp }, "The Linear app's client ID and secret, stored as <client id>:<client secret>. This is the one thing to store: the factory fetches and renews the app token itself and reads and writes with it. See docs/factory/setup.md.")}
        {L.read_key.found && <div className="dcheck"><div><Tone tone="ok">connected</Tone> <b>Personal key (optional)</b> <Mute>Keychain item {L.read_key.service}. Only needed so init can create missing statuses and labels.</Mute></div></div>}
      </div>
      {L.teams.length > 0 && <p className="mute">Teams in your workspace: {L.teams.map((t: Any) => `${t.key} (${t.name})`).join(", ")}</p>}
    </Card>
  );
}

function Output({ lines, label }: { lines: Any[]; label: string }) {
  const el = useRef<HTMLDivElement>(null);
  useEffect(() => { if (el.current) el.current.scrollTop = el.current.scrollHeight; }, [lines.length]);
  return (
    <div className="docout" ref={el} data-testid={label} aria-label={label}>
      {lines.map((l, i) => <div key={i} className={l.level === "fail" ? "fail" : l.level === "ok" ? "ok" : ""}>{l.text}</div>)}
    </div>
  );
}

export default function Setup() {
  const { askConfig, setupRun, connected } = useDash();
  const local = isLocal();
  const [st, setSt] = useState<Any>(null);
  const [folder, setFolder] = useState("");
  const [pick, setPick] = useState(false);
  const [det, setDet] = useState<Any>(null);
  const [vals, setVals] = useState<Values>({});
  const [prev, setPrev] = useState<Any>(null);
  const [problems, setProblems] = useState<string[]>([]);
  const [busy, setBusy] = useState("");
  const loadState = useCallback(() => { void askConfig("setup_state", {}).then((r) => { if (r.ok) setSt(r); else setProblems(r.problems || []); }); }, [askConfig]);
  useEffect(() => { if (local && connected) loadState(); }, [local, connected, loadState]);
  const back = async (kind: string, body: Record<string, unknown>) => {
    setProblems([]);
    const r = await askConfig(kind, body);
    if (!r.ok) setProblems(r.problems || ["Something went wrong."]);
    return r;
  };

  if (!local) {
    return (
      <Grid><Card wide title="Setup">
        <p>Setup is only available at the factory Mac, not through this address. Open the dashboard on the Mac (<code>http://bulletfarm.localhost:27272/#setup</code>) to add a project.</p>
        <p className="mute">This page is for viewing from a phone: nothing here can be changed.</p>
      </Card></Grid>
    );
  }

  const detect = async (f: string) => {
    setBusy("detect"); setPrev(null);
    const r = await back("setup_detect", { folder: f });
    setBusy("");
    if (!r.ok) { setDet(null); return; }
    setDet(r); setFolder(r.folder);
    const d = r.detected, c = d.commands || {};
    const team = r.linear.teams.length === 1 ? r.linear.teams[0].key : "";
    setVals({ name: d.name || "", slug: d.slug || "", github: d.github || "", default_branch: d.default_branch || "", team_key: team,
      branch_prefix: "", owner: r.linear.owner || "", install: c.install || "", test: c.test || "", lint: c.lint || "" });
  };
  const withPrefix = (v: Values): Values => ({ ...v, branch_prefix: v.branch_prefix || (v.slug && v.team_key ? `${v.slug}/${v.team_key.toLowerCase()}-` : "") });
  const preview = async () => {
    setBusy("preview");
    const r = await back("setup_preview", { folder, values: withPrefix(vals) });
    setBusy("");
    if (r.ok) setPrev(r);
  };
  const run = async () => {
    setBusy("run");
    await back("setup_run", { folder, values: withPrefix(vals) });
    setBusy("");
  };
  const res = setupRun.result;
  const exists = det?.config_exists;
  const running = setupRun.running;
  const L = det?.linear;

  return (
    <Grid>
      {problems.map((p, i) => <div key={i} className="warnbox wide">{p}</div>)}
      <Prereqs items={st?.prereqs || null} reload={loadState} />

      <Card wide title="2. Project folder" note="The folder of the project's own git checkout. Nothing is written until you start the setup run.">
        <div className="savebtns">
          <TextInput aria-label="project folder" placeholder="/path/to/my-project" value={folder} onChange={(e) => setFolder(e.currentTarget.value)} style={{ flex: "1 1 20em" }} />
          <Button variant="default" onClick={() => setPick(!pick)}>Browse…</Button>
          <Button disabled={!folder.trim() || busy === "detect"} onClick={() => void detect(folder)}>Detect</Button>
        </div>
        {pick && <Picker start={st?.home || ""} onPick={(p) => { setFolder(p); setPick(false); void detect(p); }} onClose={() => setPick(false)} />}
        {det && !exists && (
          <div className="opts" style={{ marginTop: 10 }}>
            {FIELDS.map(([k, label, help]) => (
              <div key={k} className="opt">
                <div className="optname">{label}</div>
                <div className="optval">
                  {k === "team_key" && det.linear.teams.length > 1
                    ? <NativeSelect aria-label={label} value={vals[k]} data={[{ value: "", label: "Choose a team" }, ...det.linear.teams.map((t: Any) => ({ value: t.key, label: `${t.key} ${t.name}` }))]} onChange={(e) => setVals({ ...vals, [k]: e.currentTarget.value })} />
                    : <TextInput aria-label={label} value={vals[k] || ""} onChange={(e) => setVals({ ...vals, [k]: e.currentTarget.value })} />}
                </div>
                <div className="optsrc mute">{help}</div>
              </div>
            ))}
          </div>
        )}
        {det && exists && <p className="mute">{folder} already has a factory.yaml. Setup uses it as it is and adds only what is missing; running it again changes nothing that is already there.</p>}
      </Card>

      {L && <Linear L={L} />}

      {det && (
        <Card wide title="4. What setup will add">
          <div className="savebtns"><Button variant="default" disabled={busy === "preview" || running} onClick={() => void preview()}>Show the config and files</Button></div>
          {prev && (
            <>
              <p><b>Config</b> <Mute>{exists ? "the project's own factory.yaml" : "written to factory.yaml in the project"}</Mute></p>
              <div className="docout" data-testid="setup-config">{prev.config.split("\n").map((l: string, i: number) => <div key={i}>{l || " "}</div>)}</div>
              <p><b>Files in the project folder</b></p>
              <ul className="dchecks">{prev.files.map((f: Any) => <li key={f.path} className="dcheck"><code>{f.path}</code> <Mute>{f.action}</Mute></li>)}</ul>
              <p><b>Also on this Mac</b></p>
              <ul>{prev.also.map((a: string) => <li key={a}>{a}</li>)}</ul>
            </>
          )}
        </Card>
      )}

      {det && (
        <Card wide title="5. Set up" note="Starting asks for your Mac password or Touch ID. The prompt names the folder and the commands that will be saved. Setup never commits or pushes in the project.">
          <div className="savebtns">
            <Button disabled={busy === "run" || running || !linearReady(L)} onClick={() => void run()}>{running ? "Running…" : "Run factory init"}</Button>
            {!linearReady(L) && <span className="warn">Store the Linear app credentials first (step 3), then detect again.</span>}
          </div>
          {(running || setupRun.lines.length > 0) && <Output lines={setupRun.lines} label="setup-output" />}
          {running && <p className="mute">Running {setupRun.step === "doctor" ? "the doctor" : "factory init"}…</p>}
          {res && !running && (
            <div style={{ marginTop: 10 }} data-testid="setup-result">
              {res.init_exit !== 0
                ? <Pill tone="bad">factory init did not finish (exit {String(res.init_exit)}). Read the output above, fix what it names, and run it again.</Pill>
                : res.doctor_exit === 0 ? <Pill tone="ok">Healthy: the doctor passed {res.passed} checks.</Pill>
                : <Pill tone="bad">The doctor found {res.failed} problem{res.failed === 1 ? "" : "s"}. Each failed check above has a fix under it; run the setup again after applying it.</Pill>}
              {res.commit.length > 0 && (
                <p>Setup does not commit anything. Commit these files in <code>{res.folder}</code> yourself:</p>
              )}
              <ul>{res.commit.map((f: string) => <li key={f}><code>{f}</code></li>)}</ul>
            </div>
          )}
        </Card>
      )}
    </Grid>
  );
}
