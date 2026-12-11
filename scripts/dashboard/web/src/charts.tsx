// Charts: Mantine charts for bars, lines and areas; recharts directly for the scatter, because a point needs a link in
// its tooltip and the percentile lines. Tooltips open on tap (recharts shows them on touch), so values can be read on a phone.
import { Paper, Text } from "@mantine/core";
import { AreaChart, BarChart, LineChart } from "@mantine/charts";
import { CartesianGrid, ReferenceLine, ResponsiveContainer, Scatter, ScatterChart, Tooltip, XAxis, YAxis } from "recharts";
import { isHttp } from "./format";

// Chart colors are real colors, not CSS variables: SVG presentation attributes do not resolve var(). The palette follows the
// system light or dark setting; a change of setting reloads the page.
const DARK = typeof matchMedia === "function" && matchMedia("(prefers-color-scheme: dark)").matches;
if (typeof matchMedia === "function") matchMedia("(prefers-color-scheme: dark)").addEventListener?.("change", () => location.reload());
export const COL: string[] = DARK
  ? ["#6d9bff", "#f0974a", "#3cc7c7", "#a78bfa", "#f06595", "#8c9ab0", "#51b865", "#ffe066", "#9c36b5", "#a0673f", "#dbe4ff", "#4257c9"]
  : ["#2f6fed", "#e07a1f", "#17a2a2", "#8b5cf6", "#d6336c", "#6b7a90", "#2b8a3e", "#d9b800", "#6a1b7a", "#8d5524", "#38b6e8", "#1b2f6b"];
export const TONE = DARK ? { ok: "#4cc38a", warn: "#e3b341", bad: "#f06a6a" } : { ok: "#1a8f4c", warn: "#b7791f", bad: "#c53030" };
export const EmptyNote = ({ text = "No data yet." }: { text?: string }) => <Text c="dimmed" py={8}>{text}</Text>;

const H = 220;
const xAxis = { interval: "preserveStartEnd" as const, minTickGap: 14 };

export type Serie = { name: string; color: string; label?: string };

/** Stacked bars: one row per category; keys are series names. */
export function Bars({ rows, series, fmt = String, stacked = true, yMax, yTicks }: {
  rows: Array<Record<string, string | number>>; series: Serie[]; fmt?: (v: number) => string; stacked?: boolean; yMax?: number; yTicks?: number[];
}) {
  if (!rows.length) return <EmptyNote />;
  return (
    <BarChart h={H} data={rows} dataKey="cat" series={series} type={stacked ? "stacked" : "default"}
      withLegend={series.length > 1} legendProps={{ verticalAlign: "bottom", height: 64 }}
      valueFormatter={fmt} xAxisProps={xAxis}
      yAxisProps={{ width: 44, ...(yMax != null ? { domain: [0, yMax] } : {}), ...(yTicks ? { ticks: yTicks } : {}) }}
      tickLine="y" withTooltip barProps={{ isAnimationActive: false }} />
  );
}

export function Lines({ rows, series, fmt = String, yMax }: { rows: Array<Record<string, string | number | null>>; series: Serie[]; fmt?: (v: number) => string; yMax?: number }) {
  if (!rows.length) return <EmptyNote />;
  return (
    <LineChart h={H} data={rows} dataKey="cat" series={series} curveType="linear" connectNulls={false} lineProps={{ isAnimationActive: false }}
      withLegend={series.length > 1} legendProps={{ verticalAlign: "bottom", height: 64 }}
      valueFormatter={fmt} xAxisProps={xAxis} yAxisProps={{ width: 44, ...(yMax != null ? { domain: [0, yMax] } : {}) }} tickLine="y" />
  );
}

export function Areas({ rows, series }: { rows: Array<Record<string, string | number>>; series: Serie[] }) {
  if (!rows.length || !series.length) return <EmptyNote />;
  return (
    <AreaChart h={H} data={rows} dataKey="cat" series={series} type="stacked" withLegend legendProps={{ verticalAlign: "bottom", height: 56 }}
      xAxisProps={xAxis} yAxisProps={{ width: 44, allowDecimals: false }} tickLine="y" fillOpacity={0.8} withDots={false} areaProps={{ isAnimationActive: false }} />
  );
}

/** Horizontal bars with the label above or beside the bar; rows already sorted. */
export function HBars({ rows, fmt = String }: { rows: Array<{ label: string; val: number; title?: string }>; fmt?: (v: number) => string }) {
  if (!rows.length) return <EmptyNote />;
  const data = rows.map((r) => ({ cat: r.label, value: r.val }));
  return (
    <BarChart h={Math.max(120, 34 * rows.length + 24)} data={data} dataKey="cat" orientation="vertical"
      series={[{ name: "value", color: COL[0], label: "Value" }]} valueFormatter={fmt}
      yAxisProps={{ width: 110, interval: 0 }} tickLine="x" withTooltip barProps={{ isAnimationActive: false }} />
  );
}

export type Pt = { x: number; y: number; tip: string; url?: string; color?: string };
export type HLine = { y: number; name: string; color: string };
type Group = { name: string; color: string; points: Pt[] };

function PointTip({ active, payload }: { active?: boolean; payload?: Array<{ payload: Pt }> }) {
  const p = payload?.[0]?.payload;
  if (!active || !p) return null;
  return (
    <Paper withBorder p="xs" shadow="sm" maw={300}>
      <Text size="sm">{p.tip}</Text>
      {isHttp(p.url) && <a href={p.url} target="_blank" rel="noopener">Open in the tracker</a>}
    </Paper>
  );
}

/** Points grouped by color; both axes start at round values. Tap a point to read it and follow its link. */
export function Scatter2({ points, xFmt, yFmt = String, xZero = false, hlines = [], groups }: {
  points: Pt[]; xFmt: (v: number) => string; yFmt?: (v: number) => string; xZero?: boolean; hlines?: HLine[]; groups?: Group[];
}) {
  if (!points.length) return <EmptyNote />;
  const gs: Group[] = groups || [{ name: "points", color: points[0].color || COL[0], points }];
  const maxY = Math.max(...points.map((p) => p.y), ...hlines.map((l) => l.y));
  return (
    <ResponsiveContainer width="100%" height={H}>
      <ScatterChart margin={{ top: 8, right: 16, bottom: 4, left: 0 }}>
        <CartesianGrid stroke="currentColor" strokeOpacity={0.15} vertical={false} />
        <XAxis type="number" dataKey="x" domain={xZero ? [0, "auto"] : ["dataMin", "dataMax"]} tickFormatter={xFmt} tickCount={4} tick={{ fontSize: 11 }} />
        <YAxis type="number" dataKey="y" domain={[0, Math.ceil(maxY * 1.05)]} tickFormatter={yFmt} width={48} tick={{ fontSize: 11 }} />
        <Tooltip trigger="click" content={<PointTip />} wrapperStyle={{ pointerEvents: "auto", zIndex: 5 }} cursor={false} />
        {hlines.map((l) => (
          <ReferenceLine key={l.name} y={l.y} stroke={l.color} strokeDasharray="5 3" strokeWidth={1.5}
            label={{ value: `${l.name}: ${yFmt(l.y)}`, position: "insideTopRight", fontSize: 11, fill: l.color }} />
        ))}
        {gs.map((g) => <Scatter key={g.name} name={g.name} data={g.points} isAnimationActive={false} fill={g.color} fillOpacity={0.85} />)}
      </ScatterChart>
    </ResponsiveContainer>
  );
}

export function Legend({ items }: { items: Array<{ name: string; color: string }> }) {
  return (
    <div className="legend">
      {items.map((k) => <span key={k.name}><i style={{ background: k.color }} />{k.name}</span>)}
    </div>
  );
}
