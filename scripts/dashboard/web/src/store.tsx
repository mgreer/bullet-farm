// Live state: the full status over HTTP on load and after every (re)connect, then pushes from the WebSocket.
// There is no polling; a dropped socket reconnects with a growing wait (0.5 s up to 30 s, with jitter).
import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from "react";

/* eslint-disable @typescript-eslint/no-explicit-any */
export type Any = any;

export type DoctorLine = { level: string; text: string };
export type DoctorState = { running: boolean; lines: DoctorLine[]; result: Any; project: string | null; started_at: number | null };
export type LogMsg = { type: "log"; name: string; text?: string; reset?: boolean };

export type SetupState = { running: boolean; folder: string | null; step: string | null; lines: DoctorLine[]; result: Any };
const emptySetup: SetupState = { running: false, folder: null, step: null, lines: [], result: null };
const emptyDoctor: DoctorState = { running: false, lines: [], result: null, project: null, started_at: null };

export type Dash = {
  data: Any;                       // the /api/status body for the selected project
  liveAt: number;                  // when that data arrived (ms)
  sel: string;
  setSel: (v: string) => void;
  connected: boolean;
  unreachable: boolean;
  projects: Any[];
  pm: Record<string, Any>;         // slug -> project
  teams: Record<string, string>;   // team key -> slug
  many: boolean;                   // rows name their project
  project: Any;                    // the selected project (or the first)
  doctor: DoctorState;
  doctorNote: string;
  setupRun: SetupState;            // the setup run on this Mac (BUL-75): init, then the doctor
  runDoctor: () => void;
  send: (m: object) => boolean;
  /** One config message (config_preview, config_save, config_browse) and its reply. Never rejects: a lost socket is a reply with problems. */
  askConfig: (kind: string, body: Record<string, unknown>) => Promise<Any>;
  onLog: (fn: (m: LogMsg) => void) => () => void;
  socketUp: () => boolean;
  epoch: number;                   // bumps on each status push or fetch, so tabs can reload what they hold
};

const Ctx = createContext<Dash | null>(null);
export const useDash = (): Dash => {
  const d = useContext(Ctx);
  if (!d) throw new Error("no dashboard provider");
  return d;
};

export const doctorToken = (): string =>
  document.querySelector<HTMLMetaElement>('meta[name="doctor-token"]')?.content || "";

const initialSel = () => new URLSearchParams(location.search).get("project") || "all";

export function DashboardProvider({ children }: { children: ReactNode }) {
  const [sel, setSelState] = useState(initialSel);
  const [data, setData] = useState<Any>(null);
  const [liveAt, setLiveAt] = useState(Date.now());
  const [connected, setConnected] = useState(true);
  const [unreachable, setUnreachable] = useState(false);
  const [doctor, setDoctor] = useState<DoctorState>(emptyDoctor);
  const [doctorNote, setDoctorNote] = useState("");
  const [setupRun, setSetupRun] = useState<SetupState>(emptySetup);
  const [epoch, setEpoch] = useState(0);

  const selRef = useRef(sel); selRef.current = sel;
  const dataRef = useRef<Any>(null);
  const wsRef = useRef<WebSocket | null>(null);
  const logSubs = useRef(new Set<(m: LogMsg) => void>());
  const pending = useRef(new Map<number, (m: Any) => void>()), nextId = useRef(0);
  const refreshing = useRef(false), pushedDuring = useRef(false), refreshTries = useRef(0);
  const refreshTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);

  const socketUp = useCallback(() => !!wsRef.current && wsRef.current.readyState === 1, []);
  const send = useCallback((m: object) => {
    if (!wsRef.current || wsRef.current.readyState !== 1) return false;
    wsRef.current.send(JSON.stringify(m));
    return true;
  }, []);

  const askConfig = useCallback((kind: string, body: Record<string, unknown>) => new Promise<Any>((resolve) => {
    const id = ++nextId.current;
    pending.current.set(id, resolve);
    if (!send({ type: kind, id, token: doctorToken(), ...body })) { pending.current.delete(id); resolve({ ok: false, problems: ["Not connected to the dashboard. Nothing was changed."] }); }
  }), [send]);

  const setSel = useCallback((v: string) => {
    selRef.current = v;
    setSelState(v);
    const u = new URL(location.href);
    if (v === "all") u.searchParams.delete("project"); else u.searchParams.set("project", v);
    history.replaceState(null, "", u);
  }, []);

  // A full state bumps the epoch (tabs that hold their own data fetch it again); a live push does not.
  const apply = useCallback((d: Any, full = true) => {
    dataRef.current = d; setData(d); setLiveAt(Date.now()); if (full) setEpoch((e) => e + 1);
  }, []);

  const refresh = useCallback(async () => {
    if (refreshing.current) { pushedDuring.current = true; return; }
    refreshing.current = true; pushedDuring.current = false;
    clearTimeout(refreshTimer.current);
    let ok = false;
    try {
      const q = () => "/api/status?project=" + encodeURIComponent(selRef.current);
      let r = await fetch(q());
      if (r.status === 404 && selRef.current !== "all") { setSel("all"); r = await fetch(q()); } // a project no longer in the registry
      apply(await r.json());
      refreshTries.current = 0; setUnreachable(false); ok = true;
    } catch {
      setUnreachable(true);
      refreshTimer.current = setTimeout(() => void refresh(), Math.min(30000, 1000 * 2 ** refreshTries.current++));
    } finally {
      refreshing.current = false;
    }
    if (ok && pushedDuring.current) { pushedDuring.current = false; void refresh(); }
  }, [apply, setSel]);

  // Choosing another project: tell the socket and fetch the new state.
  const firstSel = useRef(true);
  useEffect(() => {
    if (firstSel.current) { firstSel.current = false; return; }
    send({ type: "select", project: sel });
    void refresh();
  }, [sel, send, refresh]);

  useEffect(() => {
    let tries = 0, retry: ReturnType<typeof setTimeout> | undefined, stopped = false;
    const connect = () => {
      const s = new WebSocket(`${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/ws?project=${encodeURIComponent(selRef.current)}`);
      wsRef.current = s;
      s.onopen = () => { tries = 0; setConnected(true); void refresh(); };
      s.onmessage = (e) => {
        let m: Any; try { m = JSON.parse(e.data); } catch { return; }
        if (m.type === "log") { logSubs.current.forEach((f) => f(m)); return; }
        if (m.type === "config_result") { const f = pending.current.get(m.id); pending.current.delete(m.id); f?.(m); return; }
        if (m.type === "doctor") { setDoctor(m.state); setDoctorNote(""); return; }
        if (m.type === "doctor_notice") { setDoctorNote(m.text); return; }
        if (m.type === "setup_run") { setSetupRun(m.state); return; }
        if (m.type === "setup_line") { setSetupRun((d) => ({ ...d, lines: [...d.lines, m.line] })); return; }
        if (m.type === "doctor_line") { setDoctor((d) => ({ ...d, lines: [...d.lines, m.line] })); return; }
        if (m.type === "reload") { void refresh(); return; } // the project is gone from the registry
        if (m.project !== selRef.current) return;          // a push for the project chosen before
        if (!dataRef.current || refreshing.current) { pushedDuring.current = true; return; }
        if (m.type === "status") apply(m.data);
        else if (m.type === "live") apply({ ...dataRef.current, live: m.live, rate_limit: m.rate_limit }, false);
      };
      s.onclose = () => {
        if (wsRef.current !== s || stopped) return;
        wsRef.current = null; setConnected(false);
        pending.current.forEach((f) => f({ ok: false, problems: ["The connection dropped. Check the file before trying again: a save may have gone through."] })); pending.current.clear();
        retry = setTimeout(connect, Math.min(30000, 500 * 2 ** tries++) * (0.75 + Math.random() / 2));
      };
    };
    connect();
    return () => { stopped = true; clearTimeout(retry); clearTimeout(refreshTimer.current); const s = wsRef.current; wsRef.current = null; s?.close(); };
  }, [refresh, apply]);

  const runDoctor = useCallback(() => {
    if (!socketUp()) { setDoctorNote("Not connected to the server."); return; }
    setDoctorNote("");
    send({ type: "doctor_run", token: doctorToken(), project: selRef.current });
  }, [send, socketUp]);

  const onLog = useCallback((fn: (m: LogMsg) => void) => {
    logSubs.current.add(fn);
    return () => { logSubs.current.delete(fn); };
  }, []);

  const value = useMemo<Dash>(() => {
    const projects: Any[] = data?.projects || [];
    const pm = Object.fromEntries(projects.map((p) => [p.slug, p]));
    const teams: Record<string, string> = {};
    projects.forEach((p) => { if (p.team_key && !(p.team_key in teams)) teams[p.team_key] = p.slug; });
    const project = pm[sel] || projects[0] || { name: "Factory", slug: "", statuses: { ready_to_implement: "Ready to implement", done: "Done", needs_action: "Needs action" } };
    return { data, liveAt, sel, setSel, connected, unreachable, projects, pm, teams, many: sel === "all" && projects.length > 1, project, doctor, doctorNote, setupRun, runDoctor, send, askConfig, onLog, socketUp, epoch };
  }, [data, liveAt, sel, setSel, connected, unreachable, doctor, doctorNote, setupRun, runDoctor, send, askConfig, onLog, socketUp, epoch]);

  return <Ctx.Provider value={value}>{children}</Ctx.Provider>;
}
