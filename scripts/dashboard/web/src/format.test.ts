import { describe, expect, it } from "vitest";
import { fmtDur, fmtTok, groupSeconds, splitKeys, usd, short, toolName, localDay } from "./format";

describe("formatting", () => {
  it("formats durations the way the old page did", () => {
    expect(fmtDur(null)).toBe("–");
    expect(fmtDur(45)).toBe("45s");
    expect(fmtDur(125)).toBe("2m 5s");
    expect(fmtDur(3700)).toBe("1h 1m");
    expect(fmtDur(86400 + 3600)).toBe("25h 0m");
    expect(fmtDur(3 * 86400 + 7200)).toBe("3d 2h");
  });
  it("formats tokens and dollars", () => {
    expect(fmtTok(null)).toBe("–");
    expect(fmtTok(999)).toBe("999");
    expect(fmtTok(1500)).toBe("1.5k");
    expect(fmtTok(2_500_000)).toBe("2.5M");
    expect(usd(1.239)).toBe("$1.24");
    expect(usd(undefined)).toBe("–");
  });
  it("shortens model and tool names and formats local days", () => {
    expect(short("claude-opus-4")).toBe("opus-4");
    expect(toolName("mcp__linear__get_issue")).toBe("get_issue");
    expect(localDay(new Date(2026, 0, 5))).toBe("2026-01-05");
  });
  it("finds issue keys in text", () => {
    expect(splitKeys("fix ABC-12 and XY-3.", ["ABC", "XY"])).toEqual(["fix ", { key: "ABC-12" }, " and ", { key: "XY-3" }, "."]);
    expect(splitKeys("nothing here", [])).toEqual(["nothing here"]);
    expect(splitKeys("ZZ-1", ["ABC"])).toEqual(["ZZ-1"]);
  });
});

describe("groupSeconds", () => {
  const at = (s: number) => new Date(Date.UTC(2026, 0, 2, 3, 0, s)).toISOString();
  const g = (s: number | null, calls: number[] = []) => ({ started_at: s == null ? null : at(s), calls: calls.map((c) => ({ at: at(c) })) });
  const now = Date.UTC(2026, 0, 2, 3, 0, 100);
  it("runs to the next group, and the last one to now while live", () => {
    expect(groupSeconds([g(0), g(30), g(50)], 0, now, true)).toBe(30);
    expect(groupSeconds([g(0), g(30), g(50)], 1, now, true)).toBe(20);
    expect(groupSeconds([g(0), g(30), g(50)], 2, now, true)).toBe(50);
  });
  it("stops at the last call when the run is not live, and is null without a time", () => {
    expect(groupSeconds([g(0, [4, 9])], 0, now, false)).toBe(9);
    expect(groupSeconds([g(0)], 0, now, false)).toBeNull();
    expect(groupSeconds([g(null), g(5)], 0, now, true)).toBeNull();
    expect(groupSeconds([g(0), g(null)], 0, now, true)).toBeNull();
  });
});
