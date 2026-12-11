import { useCallback, useEffect, useRef, useState } from "react";
import { NativeSelect, Tabs } from "@mantine/core";
import { ExtLink, NavCtx, useNav, NowProvider, Pill, TABS, useNow, type Tone } from "./common";
import { fmtDur } from "./format";
import { DashboardProvider, useDash } from "./store";
import Now from "./now";
import Errors from "./errors";
import Graphs from "./graphs";
import Flow from "./flow";
import Logs from "./logs";
import Config from "./config";
import Setup from "./setup";

const tabFromHash = () => { const h = location.hash.slice(1).split("/")[0]; return TABS.some((t) => t[0] === h) ? h : "now"; };

function StateBadge() {
  const { data, liveAt, unreachable } = useDash(), now = useNow();
  if (unreachable) return <Pill tone="bad">server unreachable</Pill>;
  if (!data) return <Pill>…</Pill>;
  const L = data.live, s = L.status?.state;
  const age = L.last_tick_age == null ? null : L.last_tick_age + (now - liveAt) / 1000;
  if (!L.status) return <Pill tone="bad">No gate status</Pill>;
  if (age != null && age > L.tick_seconds * 4) return <Pill tone="warn">Gate silent {fmtDur(age)}</Pill>;
  const tone: Tone = s === "busy" ? "ok" : s === "backoff" ? "warn" : "mute";
  return <Pill tone={tone}>{({ idle: "Idle", busy: "Busy", backoff: "Backing off" } as Record<string, string>)[s] || s}</Pill>;
}

function Header({ tab, setTab }: { tab: string; setTab: (t: string) => void }) {
  const { sel, setSel, projects, project: P, connected } = useDash();
  const one = sel !== "all" || projects.length === 1;
  useEffect(() => { document.title = `${one ? P.name : "All projects"} · Factory Status`; }, [one, P.name]);
  return (
    <header className="top">
      <div className="toprow">
        <img className="logo" src="/assets/favicon.svg" alt="" width={28} height={28} />
        <h1>{one ? `${P.name} factory` : "Factory"}</h1>
        <StateBadge />
        {!connected && <Pill tone="bad">Disconnected</Pill>}
        {projects.length > 1 && (
          <NativeSelect aria-label="project" value={sel} onChange={(e) => setSel(e.currentTarget.value)} className="projsel"
            data={[{ value: "all", label: "All projects" }, ...projects.map((p) => ({ value: p.slug, label: p.name }))]} />
        )}
      </div>
      <Tabs value={tab} onChange={(v) => v && setTab(v)}>
        <Tabs.List className="tablist" aria-label="tabs">
          {TABS.map(([id, n]) => <Tabs.Tab key={id} value={id} className="tabbtn">{n}</Tabs.Tab>)}
        </Tabs.List>
      </Tabs>
    </header>
  );
}

function Links() {
  const { data, sel, projects, project: P, liveAt } = useDash();
  if (!data) return null;
  const shown = sel === "all" ? projects : [P];
  return (
    <div className="toplinks">
      {shown.flatMap((p) => {
        const n = shown.length > 1 ? ` (${p.name})` : "";
        return [p.board_url && <span key={p.slug + "b"} className="nw"><ExtLink text="Linear board" url={p.board_url} />{n}</span>,
          p.github && <span key={p.slug + "g"} className="nw"><ExtLink text="GitHub" url={`https://github.com/${p.github}/pulls`} />{n}</span>];
      }).filter(Boolean)}
      <span className="mute stamp">updated {new Date(liveAt).toLocaleTimeString()}</span>
    </div>
  );
}

function Body({ tab }: { tab: string }) {
  const { data } = useDash();
  if (tab === "setup") return <Setup />;   // needs no project: it is the page for a Mac with none
  if (!data) return <p className="mute">Loading…</p>;
  return tab === "errors" ? <Errors /> : tab === "graphs" ? <Graphs /> : tab === "flow" ? <Flow /> : tab === "logs" ? <Logs /> : tab === "config" ? <Config /> : <Now />;
}

/** With no project set up yet, the first page is the setup page (unless the address names a tab). */
function FirstRun() {
  const { data } = useDash(), { setTab } = useNav();
  const done = useRef(false);
  useEffect(() => {
    if (done.current || !data || location.hash) return;
    done.current = true;
    const ps: Array<{ config_exists?: boolean }> = data.projects || [];
    if (ps.every((p) => p.config_exists === false)) setTab("setup");
  }, [data, setTab]);
  return null;
}

export default function App() {
  const [tab, setTabState] = useState(tabFromHash);
  const [wanted, setWanted] = useState<string | null>(null);
  const setTab = useCallback((t: string) => { location.hash = t; setTabState(t); window.scrollTo(0, 0); }, []);
  useEffect(() => { const f = () => setTabState(tabFromHash()); addEventListener("hashchange", f); return () => removeEventListener("hashchange", f); }, []);
  const openLog = useCallback((n: string) => { setWanted(n); setTab("logs"); }, [setTab]);
  const clearWanted = useCallback(() => setWanted(null), []);
  return (
    <DashboardProvider>
      <NowProvider>
        <NavCtx.Provider value={{ tab, setTab, openLog, wantedLog: wanted, clearWanted }}>
          <FirstRun />
          <Header tab={tab} setTab={setTab} />
          <main><Links /><Body tab={tab} /></main>
        </NavCtx.Provider>
      </NowProvider>
    </DashboardProvider>
  );
}
