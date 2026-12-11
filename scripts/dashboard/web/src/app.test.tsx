import { act, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { MantineProvider } from "@mantine/core";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import App from "./App";

/* ---------- fakes: the server's JSON and a WebSocket the tests drive ---------- */
class FakeSocket {
  static all: FakeSocket[] = [];
  readyState = 0; sent: Array<Record<string, unknown>> = []; url: string;
  onopen: (() => void) | null = null; onmessage: ((e: { data: string }) => void) | null = null; onclose: (() => void) | null = null;
  constructor(url: string) { this.url = url; FakeSocket.all.push(this); }
  send(d: string) { this.sent.push(JSON.parse(d)); }
  close() { this.readyState = 3; }
  open() { this.readyState = 1; this.onopen?.(); }
  push(m: object) { this.onmessage?.({ data: JSON.stringify(m) }); }
  drop() { this.readyState = 3; this.onclose?.(); }
}
const proj = (slug: string, name: string) => ({ slug, name, team_key: slug.toUpperCase().slice(0, 3), workspace_url: `https://t.example/${slug}`, board_url: `https://t.example/${slug}/board`, github: `o/${slug}`, statuses: { ready_to_implement: "Ready to implement", done: "Done", needs_action: "Needs action" } });
const status = (projects: ReturnType<typeof proj>[], over: Record<string, unknown> = {}) => ({
  projects, registry_problems: [], problems: [], gate: [], runs: [{ exit: 0, cost_usd: 1.5, wall_seconds: 90, issues: ["ACM-1"], day: "2026-01-02" }],
  live: { runs: [], status: { state: "idle", checked_at: new Date().toISOString(), next_check_at: new Date().toISOString() }, last_tick_age: 5, tick_seconds: 60 },
  board: { queue: [{ key: "ACM-3", title: "Queued thing", url: "https://t.example/ACM-3", labels: ["S"], prs: [], state: "Ready", project: projects[0].slug }], in_flight: [], attention: [], done: 7, states: { Done: 7 }, next_project: null, missing: false, as_of: new Date().toISOString() },
  series: { days: [{ day: "2026-01-02", cost: 1.5, runs: 1, errors: 0, warnings: 0, busy_seconds: 60, sleep_minutes: 0, by_model: {}, by_project: {}, done: 1, output_tokens: 3 }], models: [], issue_cost: [], cycles: [], cycles_unplotted: 0 },
  rate_limit: null, ...over,
});
const ONE = [proj("acme", "Acme")], TWO = [proj("acme", "Acme"), proj("harbor", "Harbor")];
let fetchMock: ReturnType<typeof vi.fn>;
let current: ReturnType<typeof status>;
const json = (b: unknown, st = 200) => Promise.resolve({ status: st, json: () => Promise.resolve(b), text: () => Promise.resolve(typeof b === "string" ? b : JSON.stringify(b)) });

beforeEach(() => {
  FakeSocket.all = []; current = status(ONE);
  vi.stubGlobal("WebSocket", FakeSocket);
  fetchMock = vi.fn((url: string) => {
    if (url.startsWith("/api/status")) return json(current);
    if (url.startsWith("/api/logs")) return json([{ name: "gate.log" }, { name: "run-1.log" }]);
    if (url.startsWith("/api/log?")) return json("line one\nline two ACM-1");
    if (url.startsWith("/api/flow")) return json({ needs_project: true });
    if (url.startsWith("/api/config")) return json({ factory: { registry_problems: [], gate_jobs: [], run_lock: { held: false }, backoff: {}, project_count: 1 }, warnings: [], projects: [] });
    return json({}, 404);
  });
  vi.stubGlobal("fetch", fetchMock);
  document.head.innerHTML = '<meta name="doctor-token" content="tok-123">';
  history.replaceState(null, "", "/");
  location.hash = "";
});
afterEach(() => { vi.unstubAllGlobals(); });

const mount = async () => {
  render(<MantineProvider><App /></MantineProvider>);
  await act(async () => { FakeSocket.all.at(-1)!.open(); });
  await screen.findByText("Queue (1)");
  return FakeSocket.all.at(-1)!;
};

describe("live updates", () => {
  it("shows the status over HTTP, then applies a pushed live message without polling", async () => {
    const ws = await mount();
    expect(screen.getByText("Idle")).toBeInTheDocument();
    expect(screen.getAllByText("Nothing").length).toBeGreaterThan(0);
    await act(async () => { ws.push({ type: "live", project: "all", live: { ...current.live, runs: [{ issues: ["ACM-9"], kind: "sweep", elapsed_seconds: 30, idle_seconds: 1, slept_seconds: 0, alive: true, progress: {} }], status: { state: "busy" } }, rate_limit: null }); });
    expect(screen.getByText("Busy")).toBeInTheDocument();
    expect(screen.getAllByText("ACM-9").length).toBeGreaterThan(0);
  });
  it("shows Disconnected when the socket drops and fetches the full state again on reconnect", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const ws = await mount();
    const calls = () => fetchMock.mock.calls.filter((c) => String(c[0]).startsWith("/api/status")).length;
    const before = calls();
    await act(async () => { ws.drop(); });
    expect(screen.getByText("Disconnected")).toBeInTheDocument();
    await act(async () => { vi.advanceTimersByTime(1000); });
    const ws2 = FakeSocket.all.at(-1)!;
    expect(ws2).not.toBe(ws);
    await act(async () => { ws2.open(); });
    expect(screen.queryByText("Disconnected")).toBeNull();
    await waitFor(() => expect(calls()).toBeGreaterThan(before));
    vi.useRealTimers();
  });
});

describe("the project selector", () => {
  it("is hidden with one project", async () => {
    await mount();
    expect(screen.queryByLabelText("project")).toBeNull();
  });
  it("follows ?project=, writes the choice to the address and tells the socket", async () => {
    current = status(TWO);
    history.replaceState(null, "", "/?project=harbor");
    const ws = await mount();
    const sel = screen.getByLabelText("project") as HTMLSelectElement;
    expect(sel.value).toBe("harbor");
    expect(fetchMock).toHaveBeenCalledWith("/api/status?project=harbor");
    await userEvent.selectOptions(sel, "acme");
    expect(location.search).toBe("?project=acme");
    await waitFor(() => expect(ws.sent).toContainEqual({ type: "select", project: "acme" }));
    await userEvent.selectOptions(sel, "all");
    expect(location.search).toBe("");
  });
});

describe("tabs", () => {
  it("reaches every tab and keeps the choice in the address", async () => {
    await mount();
    for (const name of ["Errors", "Graphs", "Flow", "Logs", "Config", "Now"]) {
      await userEvent.click(screen.getByRole("tab", { name }));
      expect(location.hash).toBe("#" + name.toLowerCase());
    }
  });
});

describe("Config tab", () => {
  const opt = (tab: string, key: string, name: string, value: unknown, source = "file", bold = false) => ({ tab, key, name, value, source, bold });
  const cfgProject = {
    name: "Acme", slug: "acme", problems: [], repo: null, github: "o/acme", folders: {}, launchd: { jobs: [], gates: [] },
    config: { file: "/x/factory.yaml", read_from: "here", shown: "the file", differs: false, differing_keys: [], gate_read_at: null },
    tabs: [{ id: "key", name: "Key settings" }, { id: "models", name: "Models" }, { id: "automation", name: "Automation" }],
    options: [
      opt("key", "automation.merge.enabled", "Auto-merge", true, "file", true), opt("key", "automation.pickup.enabled", "Auto-pickup", false, "default", true),
      opt("models", "models.roles.implementer", "Implementer", "m-impl (high)", "models"),
      opt("automation", "automation.merge.method", "Automation merge method", "squash", "default"),
    ],
  };
  const withConfig = () => {
    const base = fetchMock.getMockImplementation() as (u: string) => unknown;
    fetchMock.mockImplementation((url: string) => url.startsWith("/api/config")
      ? json({ factory: { registry_problems: [], gate_jobs: [], run_lock: { held: false, runs: [] }, backoff: {}, project_count: 1 }, warnings: [], projects: [cfgProject] })
      : base(url));
  };
  it("opens on Key settings with the switches in bold and on or off, and keeps the chosen tab in the address", async () => {
    withConfig();
    await mount();
    await userEvent.click(screen.getByRole("tab", { name: "Config" }));
    const merge = (await screen.findByText("Auto-merge")).closest(".opt")!;
    expect(merge).toHaveClass("optbold");
    expect(within(merge as HTMLElement).getByText("on")).toBeInTheDocument();
    expect(within(screen.getByText("Auto-pickup").closest(".opt") as HTMLElement).getByText("off")).toBeInTheDocument();
    expect(screen.getByText("automation.merge.enabled")).toBeInTheDocument();
    expect(screen.queryByText("m-impl (high)")).toBeNull();
    await userEvent.click(screen.getByRole("tab", { name: "Models" }));
    expect(location.hash).toBe("#config/models");
    expect(screen.getByText("m-impl (high)")).toBeInTheDocument();
    expect(screen.queryByText("Auto-merge")).toBeNull();
  });
  it("follows the tab named in the address", async () => {
    withConfig();
    await mount();
    await userEvent.click(screen.getByRole("tab", { name: "Config" }));
    await screen.findByText("Auto-merge");
    await act(async () => { location.hash = "config/automation"; dispatchEvent(new HashChangeEvent("hashchange")); });
    expect(await screen.findByText("squash")).toBeInTheDocument();
    expect(screen.getByRole("tab", { name: "Config" })).toHaveAttribute("aria-selected", "true");
  });
});

describe("one project selector (BUL-80)", () => {
  const cp = (slug: string, name: string, v: string) => ({
    name, slug, problems: [], repo: null, github: "o/" + slug, folders: {}, launchd: { jobs: [], gates: [] },
    config: { file: "/x/factory.yaml", read_from: "here", shown: "the file", differs: false, differing_keys: [], gate_read_at: null },
    tabs: [{ id: "key", name: "Key settings" }],
    options: [{ tab: "key", key: "limits.x", name: "Option of " + name, value: v, source: "file", bold: false }],
  });
  const withTwo = () => {
    const base = fetchMock.getMockImplementation() as (u: string) => unknown;
    fetchMock.mockImplementation((url: string) => url.startsWith("/api/config")
      ? json({ factory: { registry_problems: [], gate_jobs: [], run_lock: { held: false, runs: [] }, backoff: {}, project_count: 2 }, warnings: [], projects: [cp("acme", "Acme", "1"), cp("harbor", "Harbor", "2")] })
      : base(url));
  };
  it("has no second project dropdown, and Config follows the header", async () => {
    current = status(TWO); withTwo();
    await mount();
    await userEvent.click(screen.getByRole("tab", { name: "Config" }));
    expect(await screen.findByText("Choose a project above to see and change its options.")).toBeInTheDocument();
    expect(screen.queryByText("Option of Acme")).toBeNull();
    await userEvent.selectOptions(screen.getByLabelText("project"), "harbor");
    expect(await screen.findByText("Option of Harbor")).toBeInTheDocument();
    expect(screen.queryByLabelText("config project")).toBeNull();
    expect(screen.getAllByRole("combobox")).toHaveLength(1);
    await userEvent.selectOptions(screen.getByLabelText("project"), "acme");
    expect(await screen.findByText("Option of Acme")).toBeInTheDocument();
  });
  it("drops unsaved config edits when the project changes", async () => {
    const mk = (slug: string, name: string) => ({ ...cp(slug, name, "5"), edit: { factory: { editable: true, reason: null, version: "v" + slug }, models: { editable: true, reason: null, version: "m" } },
      options: [{ tab: "key", key: "limits.x", name: "Limit of " + name, value: 5, source: "file", bold: false, edit: { mode: "edit", file: "factory", key: "limits.x", type: "int", min: 1, current: 5 } }] });
    current = status(TWO);
    const base = fetchMock.getMockImplementation() as (u: string) => unknown;
    fetchMock.mockImplementation((url: string) => url.startsWith("/api/config")
      ? json({ factory: { registry_problems: [], gate_jobs: [], run_lock: { held: false, runs: [] }, backoff: {}, project_count: 2 }, warnings: [], projects: [mk("acme", "Acme"), mk("harbor", "Harbor")] })
      : base(url));
    history.replaceState(null, "", "/?project=acme");
    await mount();
    await userEvent.click(screen.getByRole("tab", { name: "Config" }));
    const n = await screen.findByLabelText("Limit of Acme");
    await userEvent.clear(n); await userEvent.type(n, "9");
    expect(screen.getByLabelText("Limit of Acme")).toHaveValue("9");
    await userEvent.selectOptions(screen.getByLabelText("project"), "harbor");
    expect(await screen.findByLabelText("Limit of Harbor")).toHaveValue("5");
    await userEvent.selectOptions(screen.getByLabelText("project"), "acme");
    expect(await screen.findByLabelText("Limit of Acme")).toHaveValue("5");
  });
  it("keeps the links out of the fixed header", async () => {
    await mount();
    expect(screen.getByText("Linear board").closest("header")).toBeNull();
    expect(screen.getByText(/^updated /).closest("header")).toBeNull();
  });
  it("shows only the selected project's doctor result", async () => {
    current = status(TWO);
    history.replaceState(null, "", "/?project=acme");
    const ws = await mount();
    const done = { type: "doctor", state: { running: false, lines: [{ level: "ok", text: "ok    1 tools: fine" }, { level: "FAIL", text: "FAIL  2 github: not logged in" }], result: { exit: 1, failed: 1, passed: 1, seconds: 3, finished_at: Date.now() / 1000 }, project: "acme", started_at: 1 } };
    await act(async () => { ws.push(done); });
    expect(screen.getByTestId("doctor-checks")).toBeInTheDocument();
    await userEvent.selectOptions(screen.getByLabelText("project"), "harbor");
    expect(screen.queryByTestId("doctor-checks")).toBeNull();
    expect(screen.queryByText(/1 check failed/)).toBeNull();
    await userEvent.selectOptions(screen.getByLabelText("project"), "acme");
    expect(screen.getByTestId("doctor-checks")).toBeInTheDocument();
  });
});

describe("Config editing", () => {
  const ed = (o: object) => ({ mode: "edit", file: "factory", ...o });
  const edProject = {
    name: "Acme", slug: "acme", problems: [], repo: null, github: "o/acme", folders: {}, launchd: { jobs: [], gates: [] },
    config: { file: "/x/factory.yaml", read_from: "here", shown: "the file", differs: false, differing_keys: [], gate_read_at: null },
    edit: { factory: { editable: true, reason: null as string | null, version: "v1" }, models: { editable: true, reason: null as string | null, version: "m1" } },
    tabs: [{ id: "key", name: "Key settings" }, { id: "work", name: "Work and limits" }],
    options: [
      { tab: "work", key: "limits.tick_seconds", name: "Tick seconds", value: 120, source: "file", bold: false, edit: ed({ key: "limits.tick_seconds", type: "int", min: 1, current: 120, reinstall: true }) },
      { tab: "work", key: "limits.keep_awake_during_run", name: "Keep awake", value: true, source: "default", bold: false, edit: ed({ key: "limits.keep_awake_during_run", type: "bool", current: true }) },
      { tab: "work", key: "areas", name: "Areas", value: [], source: "default", bold: false, edit: ed({ key: "areas", type: "list", current: [] }) },
      { tab: "work", key: "project.slug", name: "Slug", value: "acme", source: "file", bold: false, edit: { mode: "locked", reason: "Identity: it names the project." } },
    ],
  };
  const open = async () => {
    const base = fetchMock.getMockImplementation() as (u: string) => unknown;
    fetchMock.mockImplementation((url: string) => url.startsWith("/api/config")
      ? json({ factory: { registry_problems: [], gate_jobs: [], run_lock: { held: false, runs: [] }, backoff: {}, project_count: 1 }, warnings: [], projects: [edProject] })
      : base(url));
    const ws = await mount();
    await userEvent.click(screen.getByRole("tab", { name: "Config" }));
    await userEvent.click(await screen.findByRole("tab", { name: "Work and limits" }));
    return ws;
  };
  const lastSent = (ws: { sent: Array<Record<string, unknown>> }, type: string) => ws.sent.filter((m) => m.type === type).at(-1)!;
  it("draws a field for each type, a reason for a locked option, and refuses an invalid number before sending", async () => {
    await open();
    expect(screen.getByRole("switch", { name: "Keep awake" })).toBeChecked();
    expect(screen.getByRole("textbox", { name: "Tick seconds" }) ?? screen.getByLabelText("Tick seconds")).toBeInTheDocument();
    expect(screen.getByText(/Locked: Identity/)).toBeInTheDocument();
    expect(screen.queryByRole("textbox", { name: "Slug" })).toBeNull();
    const save = screen.getByRole("button", { name: "Save" });
    expect(save).toBeDisabled();
    const n = screen.getByLabelText("Tick seconds");
    await userEvent.clear(n); await userEvent.type(n, "0");
    expect(await screen.findByText("must be 1 or more")).toBeInTheDocument();
    expect(save).toBeDisabled();
  });
  it("shows old and new before saving, sends the token, and saves only after the confirmation", async () => {
    const ws = await open();
    const n = screen.getByLabelText("Tick seconds");
    await userEvent.clear(n); await userEvent.type(n, "90");
    await userEvent.click(screen.getByRole("button", { name: "Save" }));
    const pre = lastSent(ws, "config_preview");
    expect(pre).toMatchObject({ token: "tok-123", project: "acme", file: "factory", base: "v1", changes: { "limits.tick_seconds": 90 } });
    expect(ws.sent.some((m) => m.type === "config_save")).toBe(false);
    await act(async () => { ws.push({ type: "config_result", id: pre.id, kind: "config_preview", ok: true, problems: [], confirm: { automation: [] },
      changes: [{ key: "limits.tick_seconds", old: 120, new: 90 }], reinstall: [{ key: "limits.tick_seconds", command: "\"$BF_HOME/factory/bin/factory\" upgrade" }] }); });
    const rev = await screen.findByRole("region", { name: "changes to factory.yaml" });
    expect(within(rev).getByText("120")).toBeInTheDocument();
    expect(within(rev).getByText("90")).toBeInTheDocument();
    expect(within(rev).getByText(/factory\/bin\/factory/)).toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "Confirm and save" }));
    const sv = lastSent(ws, "config_save");
    expect(sv).toMatchObject({ token: "tok-123", changes: { "limits.tick_seconds": 90 } });
    await act(async () => { ws.push({ type: "config_result", id: sv.id, kind: "config_save", ok: true, problems: [], changes: [{ key: "limits.tick_seconds", old: 120, new: 90 }], reinstall: [] }); });
    expect(await screen.findByText(/Saved 1 change in factory.yaml/)).toBeInTheDocument();
  });
  it("shows the server's problems and does not offer to save", async () => {
    const ws = await open();
    await userEvent.click(screen.getByRole("switch", { name: "Keep awake" }));
    await userEvent.click(screen.getByRole("button", { name: "Save" }));
    const pre = lastSent(ws, "config_preview");
    await act(async () => { ws.push({ type: "config_result", id: pre.id, kind: "config_preview", ok: false, problems: ["limits.keep_awake_during_run: expected bool"], changes: [] }); });
    expect(await screen.findByText("limits.keep_awake_during_run: expected bool")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Confirm and save" })).toBeDisabled();
  });
  it("says why a file tracked in git is read-only and draws no fields for it", async () => {
    edProject.edit.factory = { editable: false, reason: "factory.yaml is on origin/main. Change it in a pull request.", version: "v1" };
    const ro = edProject.options.map((o) => (o.edit.mode === "edit" ? { ...o, edit: { mode: "readonly", reason: "x" } } : o));
    const saved = edProject.options; edProject.options = ro as typeof saved;
    await open();
    expect(screen.getByText(/Read-only here: factory.yaml is on origin\/main/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Save" })).toBeNull();
    edProject.options = saved; edProject.edit.factory = { editable: true, reason: null, version: "v1" };
  });
});

describe("Run doctor", () => {
  it("sends the page's token and the project, and shows the lines it gets back", async () => {
    const ws = await mount();
    await userEvent.click(screen.getByRole("button", { name: "Run doctor" }));
    expect(ws.sent).toContainEqual({ type: "doctor_run", token: "tok-123", project: "all" });
    await act(async () => {
      ws.push({ type: "doctor", state: { running: true, lines: [], result: null, project: "acme", started_at: Date.now() / 1000 } });
      ws.push({ type: "doctor_line", line: { level: "ok", text: "ok 1 tools" } });
      ws.push({ type: "doctor_line", line: { level: "fail", text: "FAIL 2 github" } });
    });
    expect(screen.getByRole("button", { name: "Running…" })).toBeDisabled();
    const out = screen.getByTestId("doctor-output");
    expect(within(out).getByText("FAIL 2 github")).toHaveClass("fail");
    await act(async () => { ws.push({ type: "doctor", state: { running: false, lines: [{ level: "fail", text: "FAIL 2 github" }], result: { exit: 1, failed: 1, passed: 1, seconds: 3, finished_at: Date.now() / 1000 }, project: "acme", started_at: 1 } }); });
    expect(screen.getByText("1 check failed")).toBeInTheDocument();
  });
  it("lists the checks with failures first, each with its fix and a copy button", async () => {
    const ws = await mount();
    const written: string[] = [];
    Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText: (t: string) => { written.push(t); return Promise.resolve(); } } });
    const lines = [
      { level: "ok", text: "ok    1 tools: git 2.54.0" },
      { level: "FAIL", text: "FAIL  2 github: gh is not logged in (gh auth login)" },
      { level: "fix", text: "     fix (run): gh auth login" },
      { level: "ok", text: "ok    3 config: valid" },
      { level: "FAIL", text: "FAIL  7 repo: no origin remote" },
      { level: "fix", text: "     fix (manual): Add an origin remote (docs: docs/factory/setup.md#fixing-a-failed-check)" },
    ];
    await act(async () => { ws.push({ type: "doctor", state: { running: false, lines, result: { exit: 1, failed: 2, passed: 2, seconds: 3, finished_at: Date.now() / 1000 }, project: "acme", started_at: 1 } }); });
    const list = screen.getByTestId("doctor-checks");
    const items = within(list).getAllByRole("listitem");
    expect(items.map((li) => li.className)).toEqual(["dcheck fail", "dcheck fail", "dcheck ok", "dcheck ok"]);
    expect(items[0]).toHaveTextContent("2 github");
    expect(items[0]).toHaveTextContent("gh auth login");
    expect(items[1]).toHaveTextContent("Add an origin remote");
    expect(items[1]).toHaveTextContent("docs/factory/setup.md#fixing-a-failed-check");
    await userEvent.click(within(items[0]).getByRole("button", { name: "Copy the fix for check 2" }));
    expect(written).toEqual(["gh auth login"]);
    expect(within(items[2]).queryByRole("button")).toBeNull();
    expect(ws.sent.filter((m) => m.type === "doctor_run")).toEqual([]);   // copying runs nothing
  });
  it("is disabled until one project is chosen when several are shown", async () => {
    current = status(TWO);
    await mount();
    expect(screen.getByRole("button", { name: "Run doctor" })).toBeDisabled();
    expect(screen.getByText(/Choose a project above first/)).toBeInTheDocument();
  });
  it("says so when the socket is down", async () => {
    const ws = await mount();
    await act(async () => { ws.readyState = 3; });
    await userEvent.click(screen.getByRole("button", { name: "Run doctor" }));
    expect(screen.getByText("Not connected to the server.")).toBeInTheDocument();
  });
});

describe("following a log", () => {
  it("asks the server to follow, appends pushed lines, and stops following when you leave", async () => {
    const ws = await mount();
    await userEvent.click(screen.getByRole("tab", { name: "Logs" }));
    await waitFor(() => expect(ws.sent.some((m) => m.type === "follow" && m.name === "gate.log")).toBe(true));
    const follow = ws.sent.find((m) => m.type === "follow")!;
    expect(follow).toMatchObject({ tail: 500, pretty: true, grep: "" });
    await act(async () => { ws.push({ type: "log", name: "gate.log", reset: true, text: "first\nsecond" }); });
    const box = screen.getByTestId("logbox");
    expect(box.textContent).toBe("first\nsecond");
    await act(async () => { ws.push({ type: "log", name: "gate.log", text: "third" }); });
    expect(box.textContent).toBe("first\nsecond\nthird");
    await act(async () => { ws.push({ type: "log", name: "other.log", text: "not mine" }); });
    expect(box.textContent).toBe("first\nsecond\nthird");
    await userEvent.click(screen.getByRole("tab", { name: "Now" }));
    expect(ws.sent).toContainEqual({ type: "unfollow" });
  });
  it("fetches once over HTTP when follow is off", async () => {
    const ws = await mount();
    await userEvent.click(screen.getByRole("tab", { name: "Logs" }));
    await waitFor(() => expect(ws.sent.some((m) => m.type === "follow")).toBe(true));
    await userEvent.click(screen.getByLabelText("follow"));
    await waitFor(() => expect(screen.getByTestId("logbox").textContent).toContain("line one"));
    expect(ws.sent).toContainEqual({ type: "unfollow" });
  });
});

/* ---------- Latest activity: a scrolling terminal of groups (BUL-59) ---------- */
describe("Latest activity", () => {
  const T0 = Date.parse("2026-01-02T03:00:00Z");
  const iso = (s: number) => new Date(T0 + s * 1000).toISOString();
  const call = (name: string, detail: string, s: number) => ({ name, detail, at: iso(s) });
  const grp = (id: string, title: string, s: number | null, calls: unknown[] = []) =>
    ({ id, kind: "text", title, started_at: s == null ? null : iso(s), call_count: calls.length, omitted_calls: 0, calls });
  const feedOf = (groups: unknown[], omitted_groups = 0) => ({ groups, omitted_groups });
  const MULTI = "set -e\ncd /tmp && grep -rn 'a very long pattern' .\necho done";
  let ws: FakeSocket;
  const pushRun = async (feed: unknown, over: Record<string, unknown> = {}) => {
    await act(async () => { ws.push({ type: "live", project: "all", live: { ...current.live, runs: [{ issues: ["ACM-9"], kind: "sweep", elapsed_seconds: 30, idle_seconds: 1, slept_seconds: 0, alive: true, progress: { feed }, ...over }], status: { state: "busy" } }, rate_limit: null }); });
  };
  const box = () => screen.getByTestId("activity");
  const geometry = (el: HTMLElement, top: number, height = 1000, client = 300) => {
    Object.defineProperty(el, "scrollHeight", { configurable: true, get: () => height });
    Object.defineProperty(el, "clientHeight", { configurable: true, get: () => client });
    Object.defineProperty(el, "scrollTop", { configurable: true, writable: true, value: top });
  };
  const user = () => userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
  beforeEach(async () => { vi.useFakeTimers({ shouldAdvanceTime: true, now: T0 + 100_000 }); ws = await mount(); });
  afterEach(() => { vi.useRealTimers(); });

  it("lists groups oldest first, closed, with a call count; opening shows the full command", async () => {
    await pushRun(feedOf([grp("g0", "Starting", 0, [call("Read", "/a", 1)]), grp("g1", "Plan the work", 10, [call("Bash", MULTI, 11), call("Grep", "foo", 12)])]));
    const titles = within(box()).getAllByRole("button");
    expect(titles[0].textContent).toContain("Starting");
    expect(titles[1].textContent).toContain("Plan the work");
    expect(titles[0]).toHaveAttribute("aria-expanded", "false");
    expect(titles[0].textContent).toContain("1 call");
    expect(titles[1].textContent).toContain("2 calls");
    expect(within(box()).queryByText("Grep")).toBeNull();
    await user().click(titles[1]);
    expect(titles[1]).toHaveAttribute("aria-expanded", "true");
    expect(within(box()).getByText("Grep")).toBeInTheDocument();
    expect(box().querySelector("code")!.textContent).toBe(MULTI);
    expect(titles[1].textContent).not.toContain("calls");
  });

  it("keeps a group the reader opened open when new data arrives", async () => {
    const g0 = grp("g0", "First", 0, [call("Bash", "ls", 1)]);
    await pushRun(feedOf([g0]));
    await user().click(within(box()).getByRole("button", { name: /First/ }));
    await pushRun(feedOf([{ ...g0, call_count: 2, calls: [...g0.calls, call("Bash", "pwd", 2)] }, grp("g1", "Second", 5)]));
    expect(within(box()).getByRole("button", { name: /First/ })).toHaveAttribute("aria-expanded", "true");
    expect(within(box()).getByText("pwd")).toBeInTheDocument();
    expect(within(box()).getByRole("button", { name: /Second/ })).toHaveAttribute("aria-expanded", "false");
  });

  it("stays pinned to the bottom while the reader is there, and stays put once they scroll up", async () => {
    await pushRun(feedOf([grp("g0", "First", 0)]));
    geometry(box(), 700);  // at the bottom: 1000 - 700 - 300 = 0
    await act(async () => { box().dispatchEvent(new Event("scroll")); });
    await pushRun(feedOf([grp("g0", "First", 0), grp("g1", "Second", 5)]));
    expect(box().scrollTop).toBe(1000);
    geometry(box(), 100);  // the reader scrolls up
    await act(async () => { box().dispatchEvent(new Event("scroll")); });
    await pushRun(feedOf([grp("g0", "First", 0), grp("g1", "Second", 5), grp("g2", "Third", 9)]));
    expect(box().scrollTop).toBe(100);
    geometry(box(), 690);  // and back down
    await act(async () => { box().dispatchEvent(new Event("scroll")); });
    await pushRun(feedOf([grp("g0", "First", 0), grp("g1", "Second", 5), grp("g2", "Third", 9), grp("g3", "Fourth", 12)]));
    expect(box().scrollTop).toBe(1000);
  });

  it("shows the time in each group, counts up the last one every second, and leaves out times it does not have", async () => {
    await pushRun(feedOf([grp("g0", "One", 0, [call("Bash", "a", 1)]), grp("g1", "Two", 65), grp("g2", "Three", 90), grp("g3", "No stamp", null)]));
    const spent = () => screen.getAllByTestId("spent").map((e) => e.textContent);
    // group 0 runs to 65 s, group 1 to 90 s; group 2 has no next stamp and the last has none of its own
    expect(spent()).toEqual(["1m 5s", "25s"]);
    await pushRun(feedOf([grp("g0", "One", 0), grp("g1", "Last", 80)]));
    expect(spent()[1]).toBe("20s");  // now is T0 + 100 s
    await act(async () => { vi.advanceTimersByTime(3000); });
    expect(spent()[1]).toBe("23s");
  });

  it("does not count up when the run is not alive", async () => {
    await pushRun(feedOf([grp("g0", "One", 0, [call("Bash", "a", 10)])]), { alive: false });
    expect(screen.getByTestId("spent").textContent).toBe("10s");
    await act(async () => { vi.advanceTimersByTime(5000); });
    expect(screen.getByTestId("spent").textContent).toBe("10s");
  });

  it("shows a log with no groups, and says when groups were left out", async () => {
    await pushRun(feedOf([]));
    expect(within(box()).getByText("Nothing yet.")).toBeInTheDocument();
    await pushRun(feedOf([grp("g10", "Late", null)], 10));
    expect(within(box()).getByText("10 earlier groups left out")).toBeInTheDocument();
    await pushRun(undefined);
    expect(within(box()).getByText("Nothing yet.")).toBeInTheDocument();
  });
});

/* ---------- Agents table: status and time (BUL-60) ---------- */
describe("Agents table", () => {
  const T0 = Date.parse("2026-01-02T03:00:00Z");
  const iso = (s: number) => new Date(T0 + s * 1000).toISOString();
  const sub = (type: string, description: string, status: string, a: number | null, b: number | null = null) =>
    ({ type, description, status, started_at: a == null ? null : iso(a), ended_at: b == null ? null : iso(b), background: false });
  let ws: FakeSocket;
  const pushRun = async (subagents: unknown[], over: Record<string, unknown> = {}) => {
    await act(async () => { ws.push({ type: "live", project: "all", live: { ...current.live, runs: [{ issues: ["ACM-9"], kind: "sweep", elapsed_seconds: 30, idle_seconds: 1, slept_seconds: 0, alive: true, progress: { subagents, subagent_count: subagents.length }, ...over }], status: { state: "busy" } }, rate_limit: null }); });
  };
  const rows = () => Array.from(document.querySelectorAll("table.agents tbody tr")).map((tr) => Array.from(tr.querySelectorAll("td")).map((td) => td.textContent));
  beforeEach(async () => { vi.useFakeTimers({ shouldAdvanceTime: true, now: T0 + 100_000 }); ws = await mount(); });
  afterEach(() => { vi.useRealTimers(); });

  it("shows two agents of one type as two rows, newest first, each with status and time", async () => {
    await pushRun([sub("implementer", "first", "done", 0, 65), sub("implementer", "fix round", "stopped", 70, 80), sub("reviewer", "review", "running", 90)]);
    expect(rows()).toEqual([["reviewer", "Running", "10s", "review"], ["implementer", "Stopped", "10s", "fix round"], ["implementer", "Done", "1m 5s", "first"]]);
  });

  it("counts a running agent up every second", async () => {
    await pushRun([sub("implementer", "x", "running", 90)]);
    expect(rows()[0][2]).toBe("10s");
    await act(async () => { vi.advanceTimersByTime(3000); });
    expect(rows()[0][2]).toBe("13s");
  });

  it("shows dashes when the log has no timestamps, and nothing runs once the run has ended", async () => {
    await pushRun([sub("implementer", "x", "running", null), sub("reviewer", "y", "done", null)]);
    expect(rows()).toEqual([["reviewer", "Done", "–", "y"], ["implementer", "Running", "–", "x"]]);
    await pushRun([sub("implementer", "x", "running", 90), sub("reviewer", "y", "done", 0, 5)], { alive: false });
    expect(rows()).toEqual([["reviewer", "Done", "5s", "y"], ["implementer", "–", "–", "x"]]);
    const one = [sub("implementer", "x", "running", 90)];
    await pushRun(one, { progress: { subagents: one, subagent_count: 1, result: { subtype: "success" } } });
    expect(rows()).toEqual([["implementer", "–", "–", "x"]]);
  });
});

/* ---------- Setup tab (BUL-75) ---------- */
describe("Setup tab", () => {
  const prereqs = [{ name: "git", ok: true, detail: "/usr/bin/git", fix: "" }, { name: "jq", ok: false, detail: "not found", fix: "brew install jq" }];
  /** Answers each setup request the page sends. */
  const answer = (ws: FakeSocket, replies: Record<string, object>) => {
    const done = new Set<number>();
    const timer = setInterval(() => {
      ws.sent.forEach((m) => {
        if (typeof m.id === "number" && !done.has(m.id) && replies[m.type as string]) { done.add(m.id); ws.push({ type: "config_result", id: m.id, kind: m.type, ...replies[m.type as string] }); }
      });
    }, 20);
    return () => clearInterval(timer);
  };
  it("opens first when no project is set up, lists prerequisites with their fixes and never asks for a secret", async () => {
    current = status(ONE.map((p) => ({ ...p, config_exists: false })));
    render(<MantineProvider><App /></MantineProvider>);
    const ws = FakeSocket.all.at(-1)!;
    const stop = answer(ws, { setup_state: { ok: true, prereqs, home: "/work/x", projects: [], run: { running: false, lines: [], result: null } } });
    await act(async () => { ws.open(); });
    expect(await screen.findByText("1. Prerequisites")).toBeInTheDocument();
    expect(await screen.findByText("brew install jq")).toBeInTheDocument();
    expect(screen.queryByLabelText(/key|token|password/i)).toBeNull();
    expect(ws.sent.find((m) => m.type === "setup_state")?.token).toBe("tok-123");
    stop();
  });
  it("shows the Linear connection with the app credentials, the config and the files to commit", async () => {
    history.replaceState(null, "", "/#setup");
    render(<MantineProvider><App /></MantineProvider>);
    const ws = FakeSocket.all.at(-1)!;
    const lin = { credentials: { service: "demo-linear-app-client", found: true, command: "security add-generic-password -s demo-linear-app-client" }, read_key: { service: "demo-linear", found: true, command: "security add-generic-password -s demo-linear" }, app_key: { service: "demo-linear-app", found: true, command: "security add-generic-password -s demo-linear-app" }, teams: [{ key: "DMO", name: "Demo" }], owner: "Pat" };
    const stop = answer(ws, {
      setup_state: { ok: true, prereqs, home: "/work/x", projects: [], run: { running: false, lines: [], result: null } },
      setup_detect: { ok: true, folder: "/work/x/demo", config_exists: false, detected: { name: "demo", slug: "demo", github: "o/demo", default_branch: "main", commands: { install: "npm ci", test: "npm test" } }, linear: lin },
      setup_preview: { ok: true, config: "project:\n  slug: demo", files: [{ path: "factory.yaml", action: "added", commit: true }], commit: ["factory.yaml"], also: ["The gate job"] },
      setup_run: { ok: true, problems: [] },
    });
    await act(async () => { ws.open(); });
    const user = userEvent.setup();
    await user.type(await screen.findByLabelText("project folder"), "/work/x/demo");
    await user.click(screen.getByRole("button", { name: "Detect" }));
    expect(await screen.findByText("App credentials")).toBeInTheDocument();
    expect(screen.getByLabelText("Install command")).toHaveValue("npm ci");
    await user.click(screen.getByRole("button", { name: "Show the config and files" }));
    expect(await screen.findByText("factory.yaml", { selector: "code" })).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Run factory init" }));
    await waitFor(() => expect(ws.sent.find((m) => m.type === "setup_run")).toBeTruthy());
    expect(ws.sent.find((m) => m.type === "setup_run")?.values).toMatchObject({ slug: "demo", team_key: "DMO", install: "npm ci", branch_prefix: "demo/dmo-" });
    await act(async () => { ws.push({ type: "setup_run", state: { running: false, folder: "/work/x/demo", step: null, lines: [{ text: "ok   1 tools: fine", level: "ok" }], result: { init_exit: 0, doctor_exit: 0, passed: 13, failed: 0, folder: "/work/x/demo", commit: ["factory.yaml"] } } }); });
    expect(await screen.findByText("Healthy: the doctor passed 13 checks.")).toBeInTheDocument();
    expect(screen.getByText(/Setup does not commit anything/)).toBeInTheDocument();
    stop();
  });
});
