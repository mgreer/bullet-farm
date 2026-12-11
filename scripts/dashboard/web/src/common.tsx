import { createContext, useContext, useEffect, useState, type ReactNode } from "react";
import { Badge, Box, Button, Paper, ScrollArea, Table, Text, Title } from "@mantine/core";
import { fmtDur, isHttp, splitKeys } from "./format";
import { useDash } from "./store";

/* ---------- navigation: the tab is in the address (#tab); a log can be opened from another tab ---------- */
export const TABS: Array<[string, string]> = [["now", "Now"], ["errors", "Errors"], ["graphs", "Graphs"], ["flow", "Flow"], ["logs", "Logs"], ["config", "Config"], ["setup", "Setup"]];
export type Nav = { tab: string; setTab: (t: string) => void; openLog: (name: string) => void; wantedLog: string | null; clearWanted: () => void };
export const NavCtx = createContext<Nav>({ tab: "now", setTab: () => {}, openLog: () => {}, wantedLog: null, clearWanted: () => {} });
export const useNav = () => useContext(NavCtx);

/** The current time, ticking each second while the page is visible: counting durations rewrite themselves from it. */
const NowCtx = createContext(Date.now());
export function NowProvider({ children }: { children: ReactNode }) {
  const [now, setNow] = useState(Date.now());
  useEffect(() => {
    const t = setInterval(() => { if (!document.hidden) setNow(Date.now()); }, 1000);
    return () => clearInterval(t);
  }, []);
  return <NowCtx.Provider value={now}>{children}</NowCtx.Provider>;
}
export const useNow = () => useContext(NowCtx);

/** A duration that keeps counting: the server pushes only when a file changes, so "3m ago" is rewritten from its start time. */
export function Counting({ t0, pre = "", suf = "" }: { t0: number; pre?: string; suf?: string }) {
  const now = useNow();
  return <span>{pre}{fmtDur((now - t0) / 1000)}{suf}</span>;
}
/** secs old when the page's data arrived */
export function Since({ secs }: { secs: number }) { const { liveAt } = useDash(); return <Counting t0={liveAt - secs * 1000} />; }
export function Ago({ iso }: { iso?: string | null }) { return iso ? <Counting t0={Date.parse(iso)} suf=" ago" /> : <>–</>; }

/* ---------- small pieces ---------- */
export type Tone = "ok" | "warn" | "bad" | "mute";
const toneColor: Record<Tone, string> = { ok: "var(--ok)", warn: "var(--warn)", bad: "var(--bad)", mute: "var(--mute)" };
export const Pill = ({ tone = "mute", children }: { tone?: Tone; children: ReactNode }) => (
  <Badge variant="outline" color={toneColor[tone]} style={{ textTransform: "none" }}>{children}</Badge>
);
export const Tone = ({ tone, children }: { tone: Tone; children: ReactNode }) => <span style={{ color: toneColor[tone] }}>{children}</span>;
export const Mute = ({ children }: { children: ReactNode }) => <span className="mute">{children}</span>;

export function ExtLink({ text, url }: { text: ReactNode; url?: string | null }) {
  return isHttp(url) ? <a href={url} target="_blank" rel="noopener">{text}</a> : <>{text}</>;
}
export function LogLink({ text, name }: { text: string; name: string }) {
  const { openLog } = useNav();
  return <a href="#logs" onClick={(e) => { e.preventDefault(); openLog(name); }}>{text}</a>;
}
export function ProjTag({ slug, force }: { slug?: string; force?: string }) {
  const { many, pm } = useDash();
  if (force) return <span className="proj">{force}</span>;
  return many && slug && pm[slug] ? <span className="proj">{pm[slug].name}</span> : null;
}
export function IssueLink({ k, slug }: { k: string; slug?: string }) {
  const { pm, project } = useDash();
  const p = pm[slug || ""] || project;
  return <ExtLink text={k} url={p?.workspace_url && `${p.workspace_url}/issue/${k}`} />;
}
/** Free text with the issue keys of the known teams linked to their tracker. */
export function Linkified({ text, slug }: { text: string; slug?: string }) {
  const { teams, pm } = useDash();
  const parts = splitKeys(text, Object.keys(teams));
  return <>{parts.map((p, i) => {
    if (typeof p === "string") return <span key={i}>{p}</span>;
    const pr = (slug && pm[slug]) || pm[teams[p.key.split("-")[0]]];
    return pr?.workspace_url ? <a key={i} href={`${pr.workspace_url}/issue/${p.key}`} target="_blank" rel="noopener">{p.key}</a> : <span key={i}>{p.key}</span>;
  })}</>;
}

/* ---------- layout ---------- */
export function Card({ title, children, wide, note }: { title?: ReactNode; children: ReactNode; wide?: boolean; note?: ReactNode }) {
  return (
    <Paper withBorder p="md" radius="md" className={wide ? "wide card" : "card"}>
      {title != null && <Title order={2} className="cardtitle">{title}</Title>}
      {children}
      {note ? <Text size="xs" c="dimmed" mt={10}>{note}</Text> : null}
    </Paper>
  );
}
export const Grid = ({ children }: { children: ReactNode }) => <div className="grid">{children}</div>;
export const Empty = ({ children, tone }: { children: ReactNode; tone?: Tone }) => <Box py={8}>{tone ? <Tone tone={tone}>{children}</Tone> : <Mute>{children}</Mute>}</Box>;
export const SubTitle = ({ children }: { children: ReactNode }) => <Title order={2} className="cardtitle next">{children}</Title>;

/** A wide table scrolls inside its own card. */
export function Tbl({ head, rows, className = "" }: { head: Array<{ h: ReactNode; n?: boolean }>; rows: ReactNode[][]; className?: string }) {
  return (
    <ScrollArea type="auto" offsetScrollbars="x">
      <Table className={("tbl " + className).trim()} verticalSpacing={6} horizontalSpacing={8}>
        <Table.Thead><Table.Tr>{head.map((c, i) => <Table.Th key={i} className={c.n ? "n" : ""}>{c.h}</Table.Th>)}</Table.Tr></Table.Thead>
        <Table.Tbody>{rows.map((r, i) => <Table.Tr key={i}>{r.map((v, j) => <Table.Td key={j} className={head[j]?.n ? "n" : ""}>{v}</Table.Td>)}</Table.Tr>)}</Table.Tbody>
      </Table>
    </ScrollArea>
  );
}

/** A long list shows a first page and lets you see more. */
export function Paged<T>({ items, size = 10, children, label = "Show more" }: { items: T[]; size?: number; children: (shown: T[]) => ReactNode; label?: string }) {
  const [n, setN] = useState(size);
  return (
    <>
      {children(items.slice(0, n))}
      {items.length > n && <Button variant="default" fullWidth mt="sm" onClick={() => setN(n + size * 2)}>{label} ({items.length - n} more)</Button>}
    </>
  );
}
