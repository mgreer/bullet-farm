import { useEffect, useState } from "react";
import { Button, Chip, NativeSelect, NumberInput, Switch, TagsInput, TextInput } from "@mantine/core";
import { Mute, Tone } from "./common";
import { useDash, type Any } from "./store";
import { SIZES, same, validate, type Edit } from "./validate";

/** A value in a sentence: on/off, a list with commas, a map as S 45, M 90. */
export const fmtVal = (v: unknown): string =>
  v == null || v === "" ? "not set" : typeof v === "boolean" ? (v ? "on" : "off") : Array.isArray(v) ? (v.length ? v.join(", ") : "none")
    : typeof v === "object" ? Object.entries(v as object).map(([k, x]) => `${k} ${x}`).join(", ") : String(v);

/** The value a row shows: the draft if there is one (null is "back to the default"), else what the file says. */
export const valueOf = (e: Edit, drafts: Record<string, unknown>) => {
  const k = e.key as string;
  return k in drafts ? (drafts[k] === null ? e.default : drafts[k]) : e.current;
};
/** True when the draft would change something. */
export const isDirty = (e: Edit, drafts: Record<string, unknown>) => {
  const k = e.key as string;
  if (!(k in drafts)) return false;
  if (drafts[k] === null) return !!e.override;
  return !same(drafts[k], e.current);
};

/** Lists the names inside one allowed folder (the server never returns file contents) and hands back the chosen path. */
function Picker({ scope, pick, project, onPick, onClose }: { scope: string; pick: string; project: string; onPick: (p: string) => void; onClose: () => void }) {
  const { askConfig } = useDash();
  const [dir, setDir] = useState("");
  const [r, setR] = useState<Any>(null);
  useEffect(() => {
    let live = true;
    setR(null);
    void askConfig("config_browse", { project, scope, path: dir }).then((x) => { if (live) setR(x); });
    return () => { live = false; };
  }, [dir, scope, project, askConfig]);
  const up = dir.includes("/") ? dir.slice(0, dir.lastIndexOf("/")) : "";
  const join = (n: string) => (dir ? `${dir}/${n}` : n);
  const full = (rel: string) => (scope === "home" ? `~/${rel}` : rel);
  return (
    <div className="picker" role="group" aria-label="choose a path">
      <div className="pickhead">
        <code>{scope === "home" ? "~/" : "repository/"}{dir}</code>
        <Button size="xs" variant="default" disabled={!dir} onClick={() => setDir(up)}>Up</Button>
        {pick === "dir" && <Button size="xs" disabled={!dir} onClick={() => onPick(full(dir))}>Use this folder</Button>}
        <Button size="xs" variant="subtle" onClick={onClose}>Close</Button>
      </div>
      {!r ? <Mute>Loading…</Mute> : r.error ? <Tone tone="bad">{r.error}</Tone> : (
        <ul className="pickl">
          {r.entries.map((x: Any) => (
            <li key={x.name}>
              <button type="button" className="linkbtn" onClick={() => (x.dir ? setDir(join(x.name)) : pick === "file" ? onPick(full(join(x.name))) : undefined)}
                disabled={!x.dir && pick !== "file"}>{x.dir ? `${x.name}/` : x.name}</button>
            </li>
          ))}
          {!r.entries.length && <li><Mute>Empty.</Mute></li>}
        </ul>
      )}
    </div>
  );
}

/** One field, drawn from the option's edit descriptor: a switch, a number with its minimum, a dropdown, chips or a path with a picker. */
export function Field({ name, e, value, onChange, error, project }: { name: string; e: Edit; value: unknown; onChange: (v: unknown) => void; error: string | null; project: string }) {
  const [picking, setPicking] = useState(false);
  const err = error || undefined;
  const reset = e.resettable && value !== e.default
    ? <Button size="xs" variant="subtle" onClick={() => onChange(null)}>Reset to default{e.default ? ` (${String(e.default)})` : ""}</Button> : null;
  let body: React.ReactNode;
  switch (e.type) {
    case "bool":
      body = <Switch checked={value === true} onChange={(ev) => onChange(ev.currentTarget.checked)} aria-label={name} label={value === true ? "on" : "off"} />;
      break;
    case "int":
      body = <NumberInput value={typeof value === "number" || typeof value === "string" ? value : ""} onChange={onChange} min={e.min} allowDecimal={false} aria-label={name} error={err} />;
      break;
    case "enum":
      body = <NativeSelect value={String(value ?? "")} onChange={(ev) => onChange(ev.currentTarget.value)} aria-label={name} error={err}
        data={[...(value != null && !(e.choices || []).includes(String(value)) ? [String(value)] : []), ...(e.choices || [])]} />;
      break;
    case "sizes":
      body = (<>
        <Chip.Group multiple value={Array.isArray(value) ? (value as string[]) : []} onChange={(v) => onChange(SIZES.filter((s) => v.includes(s)))}>
          {SIZES.map((s) => <Chip key={s} value={s} mr={6}>{s}</Chip>)}
        </Chip.Group>
        {err && <div className="fielderr">{err}</div>}
      </>);
      break;
    case "sizemap": {
      const m = (value && typeof value === "object" ? value : {}) as Record<string, unknown>;
      body = (<>
        <div className="sizemap">{SIZES.map((s) => (
          <NumberInput key={s} label={s} value={(m[s] as number | string) ?? ""} min={e.min} allowDecimal={false} aria-label={`${name} ${s}`}
            onChange={(n) => onChange({ ...Object.fromEntries(SIZES.map((z) => [z, m[z]])), [s]: n })} />
        ))}</div>
        {err && <div className="fielderr">{err}</div>}
      </>);
      break;
    }
    case "list": case "paths":
      body = (<>
        <TagsInput value={Array.isArray(value) ? (value as string[]) : []} onChange={onChange} splitChars={[]} aria-label={name} error={err} placeholder="Type, then Enter" />
        {e.type === "paths" && e.browsable !== false && <Button size="xs" variant="default" mt={4} onClick={() => setPicking(true)}>Browse…</Button>}
      </>);
      break;
    case "path":
      body = (<>
        <TextInput value={typeof value === "string" ? value : ""} onChange={(ev) => onChange(ev.currentTarget.value)} aria-label={name} error={err} />
        {e.browsable !== false && <Button size="xs" variant="default" mt={4} onClick={() => setPicking(true)}>Browse…</Button>}
      </>);
      break;
    default:
      body = <TextInput value={typeof value === "string" ? value : ""} onChange={(ev) => onChange(ev.currentTarget.value)} aria-label={name} error={err} />;
  }
  return (
    <div className="field">
      {body}{reset}
      {picking && (
        <Picker scope={e.scope || "repo"} pick={e.pick || "file"} project={project} onClose={() => setPicking(false)}
          onPick={(p) => { onChange(e.type === "paths" ? Array.from(new Set([...(Array.isArray(value) ? (value as string[]) : []), p])) : p); setPicking(false); }} />
      )}
    </div>
  );
}

type Item = { key: string; file: "factory" | "models"; name: string; old: unknown; value: unknown };
type Group = { file: "factory" | "models"; changes: Record<string, unknown>; r: Any };

/** The tab's Save button. It checks the changes with the server (nothing is written), shows old and new values, and only then
 * saves; the server raises the macOS password prompt itself. */
export function SaveBar({ p, items, invalid, clear, reload }: { p: Any; items: Item[]; invalid: boolean; clear: (keys: string[]) => void; reload: () => void }) {
  const { askConfig } = useDash();
  const [st, setSt] = useState<{ phase: "idle" | "checking" | "review" | "saving" | "done"; groups?: Group[]; results?: Array<{ file: string; r: Any }> }>({ phase: "idle" });
  const files = Array.from(new Set(items.map((i) => i.file)));
  const body = (file: string, changes: Record<string, unknown>) => ({ project: p.slug, file, base: p.edit[file].version, changes });
  const check = async () => {
    setSt({ phase: "checking" });
    const groups: Group[] = [];
    for (const file of files) {
      const changes = Object.fromEntries(items.filter((i) => i.file === file).map((i) => [i.key, i.value]));
      groups.push({ file, changes, r: await askConfig("config_preview", body(file, changes)) });
    }
    setSt({ phase: "review", groups });
  };
  const save = async () => {
    const groups = st.groups || [];
    setSt({ phase: "saving", groups });
    const results: Array<{ file: string; r: Any }> = [];
    for (const g of groups) {
      const r = await askConfig("config_save", body(g.file, g.changes));
      results.push({ file: g.file, r });
      if (!r.ok) break;
    }
    clear(results.filter((x) => x.r.ok).flatMap((x) => Object.keys(groups.find((g) => g.file === x.file)!.changes)));
    reload();
    setSt({ phase: "done", results });
  };
  const nameOf = (k: string) => items.find((i) => i.key === k)?.name || k;
  const fileName = (f: string) => (f === "factory" ? "factory.yaml" : "models.local.yaml");
  const review = st.groups && (st.phase === "review" || st.phase === "saving");
  const prMode = p.edit?.factory?.mode === "pr";
  const allOk = !!st.groups && st.groups.every((g) => g.r.ok);
  return (
    <div className="savebar">
      {st.phase === "idle" || st.phase === "done" ? (
        <>
          <Button onClick={() => void check()} disabled={!items.length || invalid}>Save</Button>
          <Mute> {invalid ? "Fix the fields marked in red first." : items.length ? `${items.length} change${items.length > 1 ? "s" : ""} not saved yet.` : "No changes."} Saving asks for your Mac password or Touch ID.</Mute>
        </>
      ) : st.phase === "checking" ? <Mute>Checking the changes…</Mute> : null}
      {review && st.groups!.map((g) => (
        <div key={g.file} className="review" role="region" aria-label={`changes to ${fileName(g.file)}`}>
          <strong>{fileName(g.file)}</strong>
          {g.r.problems?.map((x: string, i: number) => <div key={i} className="warnbox">{x}</div>)}
          {g.r.changes?.length > 0 && (
            <ul>{g.r.changes.map((c: Any) => <li key={c.key}>{nameOf(c.key)}: <Mute>{fmtVal(c.old)}</Mute> → <strong>{fmtVal(c.new)}</strong></li>)}</ul>
          )}
          {g.file === "factory" && prMode && g.r.ok && <div className="mute">Saving opens a pull request that changes only factory.yaml. The change applies after you merge it.</div>}
          {g.r.pull_request?.existing && <div>Open pull request: <a href={g.r.pull_request.url} target="_blank" rel="noreferrer">{g.r.pull_request.url}</a></div>}
          {g.r.confirm?.automation?.length > 0 &&<div className="mute">Each automation change gets its own password prompt: {g.r.confirm.automation.join(", ")}.</div>}
          {g.r.reinstall?.length > 0 && <div className="mute">Needs a reinstall to take effect: {g.r.reinstall.map((x: Any) => x.key).join(", ")}. Afterwards run <code>{g.r.reinstall[0].command}</code></div>}
        </div>
      ))}
      {review && (
        <div className="savebtns">
          <Button onClick={() => void save()} disabled={!allOk || st.phase === "saving"} loading={st.phase === "saving"}>Confirm and save</Button>
          <Button variant="default" onClick={() => setSt({ phase: "idle" })} disabled={st.phase === "saving"}>Cancel</Button>
          {st.phase === "saving" && <Mute> Waiting for the password prompt on this Mac…</Mute>}
        </div>
      )}
      {st.phase === "done" && st.results!.map((x) => (
        <div key={x.file} role="status">
          {x.r.ok && x.r.pull_request
            ? <>
                <Tone tone="ok">Opened a pull request with {x.r.changes.length} change{x.r.changes.length > 1 ? "s" : ""} to {fileName(x.file)}: <a href={x.r.pull_request.url} target="_blank" rel="noreferrer">{x.r.pull_request.url}</a></Tone>
                <div className="mute">The gate reads this file from the default branch, so the change applies after you merge the pull request.</div>
              </>
            : x.r.ok
              ? <Tone tone="ok">Saved {x.r.changes.length} change{x.r.changes.length > 1 ? "s" : ""} in {fileName(x.file)}. The gate reads it on its next tick.</Tone>
              : <>
                  {x.r.problems.map((m: string, i: number) => <div key={i} className="warnbox">{m}</div>)}
                  {x.r.pull_request?.existing && <div>Open pull request: <a href={x.r.pull_request.url} target="_blank" rel="noreferrer">{x.r.pull_request.url}</a></div>}
                </>}
          {x.r.ok && x.r.reinstall?.length > 0 && <div className="warn">Needs a reinstall to take effect ({x.r.reinstall.map((y: Any) => y.key).join(", ")}). Run <code>{x.r.reinstall[0].command}</code></div>}
        </div>
      ))}
    </div>
  );
}
