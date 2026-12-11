import { describe, expect, it } from "vitest";
import { pathProblem, same, validate, type Edit } from "./validate";

const e = (o: Partial<Edit>): Edit => ({ mode: "edit", ...o });

describe("validate", () => {
  it("needs a whole number at or above the minimum", () => {
    const n = e({ type: "int", min: 1 });
    expect(validate(n, 5)).toBeNull();
    expect(validate(n, 0)).toBe("must be 1 or more");
    expect(validate(n, 1.5)).toBe("must be a whole number");
    expect(validate(n, "")).toBe("must be a whole number");
    expect(validate(n, "7")).toBe("must be a whole number");
    expect(validate(e({ type: "int", min: 0 }), 0)).toBeNull();
  });
  it("takes only a boolean for a switch and a listed choice for a dropdown", () => {
    expect(validate(e({ type: "bool" }), true)).toBeNull();
    expect(validate(e({ type: "bool" }), "true")).not.toBeNull();
    const m = e({ type: "enum", choices: ["squash", "merge"] });
    expect(validate(m, "merge")).toBeNull();
    expect(validate(m, "rebase")).toMatch(/must be one of/);
  });
  it("refuses empty text unless it may be empty, and a name with a slash", () => {
    expect(validate(e({ type: "str" }), "  ")).toBe("must not be empty");
    expect(validate(e({ type: "str", empty: true }), "")).toBeNull();
    expect(validate(e({ type: "name" }), "a/b")).toMatch(/plain file/);
    expect(validate(e({ type: "str" }), "a\nb")).toBe("must be one line of text");
  });
  it("checks a regular expression, and refuses one that matches an empty line", () => {
    expect(validate(e({ type: "str", regex: true }), "spend limit|rate limit")).toBeNull();
    expect(validate(e({ type: "str", regex: true }), "a|")).toMatch(/empty line/);
    expect(validate(e({ type: "str", regex: true }), "(")).toMatch(/valid/);
  });
  it("checks list items, sizes and the three size minutes", () => {
    expect(validate(e({ type: "list" }), ["a", "b"])).toBeNull();
    expect(validate(e({ type: "list" }), ["a", "a"])).toBe("must not repeat an item");
    expect(validate(e({ type: "list" }), ["a", " "])).toMatch(/each item/);
    expect(validate(e({ type: "sizes" }), ["S", "XL"])).toMatch(/S, M or L/);
    const sm = e({ type: "sizemap", min: 1 });
    expect(validate(sm, { S: 1, M: 2, L: 3 })).toBeNull();
    expect(validate(sm, { S: 1, M: 0, L: 3 })).toMatch(/M must be/);
    expect(validate(sm, { S: 1, M: 2 })).toMatch(/L must be/);
  });
  it("keeps repository paths inside the repository and home paths inside home", () => {
    expect(pathProblem("repo", "docs/a.md")).toBeNull();
    for (const v of ["/etc/passwd", "~/x", "../x", "a/../../x", ""]) expect(pathProblem("repo", v)).not.toBeNull();
    expect(pathProblem("home", "~/notes")).toBeNull();
    expect(pathProblem("home", "/Volumes/data/notes")).toBeNull();
    for (const v of ["relative", "~/../x", "~x"]) expect(pathProblem("home", v)).not.toBeNull();
    expect(validate(e({ type: "paths", scope: "repo" }), ["ok.md", "../bad"])).toMatch(/bad/);
  });
  it("lets a model be reset to its default and refuses a locked option", () => {
    expect(validate(e({ type: "enum", choices: ["a"], resettable: true }), null)).toBeNull();
    expect(validate({ mode: "locked" }, "x")).not.toBeNull();
    expect(same({ a: 1 }, { a: 1 })).toBe(true);
  });
});
