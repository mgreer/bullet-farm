/** Client-side checks of an option's new value, before anything is sent. The server checks the same rules again (and more: the
 * gate's own loader); this only saves a round trip and says what is wrong next to the field. Keep in step with
 * scripts/dashboard/configedit.py check_value(). */
export type Edit = {
  mode: string; file?: "factory" | "models"; key?: string; type?: string; min?: number; choices?: string[]; scope?: "repo" | "home";
  empty?: boolean; regex?: boolean; pick?: "file" | "dir"; current?: unknown; default?: unknown; override?: boolean; automation?: boolean; reinstall?: boolean;
  reason?: string; resettable?: boolean; role?: string; field?: string; browsable?: boolean;
};
export const SIZES = ["S", "M", "L"];
const MAX_TEXT = 500, MAX_LIST = 100;

export const same = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b);
const oneLine = (s: unknown): s is string => typeof s === "string" && !/[\0\n\r]/.test(s) && s.length <= MAX_TEXT;

export function pathProblem(scope: string | undefined, v: unknown): string | null {
  if (!oneLine(v) || !v.trim()) return "must be a path";
  const parts = v.split("/");
  if (scope === "repo") return v.startsWith("/") || v.startsWith("~") || parts.includes("..") ? "must be a path inside the repository (no leading / or ~, no ..)" : null;
  return !(v === "~" || v.startsWith("~/") || v.startsWith("/")) || parts.includes("..") ? "must be a path inside your home folder (~/... or absolute, no ..)" : null;
}

/** null when the value is acceptable, else a short reason. */
export function validate(e: Edit, v: unknown): string | null {
  if (e.mode !== "edit") return "this option cannot be changed here";
  if (e.resettable && v === null) return null; // reset to default
  switch (e.type) {
    case "bool": return typeof v === "boolean" ? null : "must be on or off";
    case "int": {
      if (typeof v !== "number" || !Number.isInteger(v)) return "must be a whole number";
      const lo = e.min ?? 0;
      return v >= lo ? null : `must be ${lo} or more`;
    }
    case "str": case "name": case "enum": {
      if (!oneLine(v)) return "must be one line of text";
      if (!v.trim() && !e.empty) return "must not be empty";
      if (e.regex && v.trim()) {
        try { if (new RegExp(v, "i").test("")) return "must not match an empty line (a branch such as a| would match every run)"; }
        catch { return "must be a valid extended regular expression"; }
      }
      if (e.type === "name" && (v === "." || v === ".." || v.includes("/"))) return "must be a plain file or folder name";
      if (e.type === "enum" && !(e.choices || []).includes(v)) return `must be one of ${(e.choices || []).join(", ")}`;
      return null;
    }
    case "path": return pathProblem(e.scope, v);
    case "list": case "paths": case "sizes": {
      if (!Array.isArray(v) || v.length > MAX_LIST) return "must be a list";
      for (const x of v) {
        if (!oneLine(x) || !x.trim()) return "each item must be one line of text";
        if (e.type === "sizes" && !SIZES.includes(x)) return "each item must be S, M or L";
        if (e.type === "paths") { const p = pathProblem(e.scope, x); if (p) return `${x}: ${p}`; }
      }
      return new Set(v).size === v.length ? null : "must not repeat an item";
    }
    case "sizemap": {
      const m = (v && typeof v === "object" ? v : {}) as Record<string, unknown>, lo = e.min ?? 0;
      for (const k of SIZES) if (typeof m[k] !== "number" || !Number.isInteger(m[k]) || (m[k] as number) < lo) return `${k} must be a whole number, ${lo} or more`;
      return null;
    }
    default: return "unknown field type";
  }
}
