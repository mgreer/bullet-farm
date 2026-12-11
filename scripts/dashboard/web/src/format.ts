// Formatting helpers, ported unchanged from the old page so every number reads the same.

export const fmtDur = (secs: number | null | undefined): string => {
  if (secs == null) return "–";
  const s = Math.round(secs);
  const d = Math.floor(s / 86400), h = Math.floor((s % 86400) / 3600), m = Math.floor((s % 3600) / 60);
  return d > 1 ? `${d}d ${h}h` : d ? `${24 + h}h ${m}m` : h ? `${h}h ${m}m` : m ? `${m}m ${s % 60}s` : `${s}s`;
};
export const fmtTok = (n: number | null | undefined): string =>
  n == null ? "–" : n >= 1e6 ? (n / 1e6).toFixed(1) + "M" : n >= 1e3 ? (n / 1e3).toFixed(1) + "k" : String(n);
export const usd = (n: number | null | undefined): string => (n == null ? "–" : "$" + n.toFixed(2));
export const when = (iso: string | number | null | undefined): string =>
  iso ? new Date(iso).toLocaleString([], { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" }) : "–";
export const clock = (iso: string | number | null | undefined): string =>
  iso ? new Date(iso).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" }) : "–";
/** Seconds spent in group i of a feed: from its first event to the first event of the next group. The last group counts
 * up to `now` while the run is live, and otherwise to its last call. null when a time needed is missing (older logs). */
export function groupSeconds(groups: Array<{ started_at?: string | null; calls?: Array<{ at?: string | null }> }>, i: number, now: number, live: boolean): number | null {
  const t0 = Date.parse(groups[i]?.started_at || "");
  if (Number.isNaN(t0)) return null;
  let t1: number;
  if (i + 1 < groups.length) t1 = Date.parse(groups[i + 1].started_at || "");
  else if (live) t1 = now;
  else t1 = Date.parse(groups[i].calls?.at(-1)?.at || "");
  return Number.isNaN(t1) ? null : Math.max(0, (t1 - t0) / 1000);
}
export const toolName =(n: string): string => String(n).replace(/^mcp__.*__/, "");
export const short = (m: string): string => String(m).replace(/^claude-/, "");
export const localDay = (t: number | Date): string => {
  const d = new Date(t);
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
};
export const num = (v: number, digits = 2): string => String(+v.toFixed(digits));
export type DoctorCheck = { n: number; name: string; ok: boolean; message: string; fix: { kind: "run" | "manual"; text: string; docs: string } | null };
/** The doctor's text lines as checks: 'ok|FAIL <n> <name>: <message>', then for a failure '     fix (run|manual): <text>'
 * (a manual step ends with ' (docs: <path>)'). Lines that are neither are ignored. */
export function parseDoctor(lines: Array<{ text: string }>): DoctorCheck[] {
  const checks: DoctorCheck[] = [];
  for (const { text } of lines) {
    const c = /^(ok|FAIL)\s+(\d+)\s+([^:\s]+):\s*(.*)$/.exec(text);
    if (c) { checks.push({ n: Number(c[2]), name: c[3], ok: c[1] === "ok", message: c[4], fix: null }); continue; }
    const f = /^\s+fix \((run|manual)\):\s*(.*)$/.exec(text);
    const last = checks[checks.length - 1];
    if (f && last && !last.ok) {
      const d = /^(.*) \(docs: (.+)\)$/.exec(f[2]);
      last.fix = { kind: f[1] as "run" | "manual", text: d ? d[1] : f[2], docs: d ? d[2] : "" };
    }
  }
  return checks;
}
/** Failures first, each group in check order. */
export const failuresFirst = (checks: DoctorCheck[]): DoctorCheck[] => [...checks.filter((c) => !c.ok), ...checks.filter((c) => c.ok)];
export const isHttp = (u: unknown): u is string => typeof u === "string" && /^https?:\/\//i.test(u);

/** Issue keys of the projects' teams (e.g. ABC-12) in free text, as pieces: plain strings and {key} objects. */
export function splitKeys(text: string, teamKeys: string[]): Array<string | { key: string }> {
  if (!teamKeys.length) return [text];
  const re = new RegExp(`\\b((?:${teamKeys.join("|")})-\\d+)\\b`, "g");
  const out: Array<string | { key: string }> = [];
  let last = 0, m: RegExpExecArray | null;
  while ((m = re.exec(text))) {
    if (m.index > last) out.push(text.slice(last, m.index));
    out.push({ key: m[1] });
    last = m.index + m[0].length;
  }
  if (last < text.length) out.push(text.slice(last));
  return out;
}
