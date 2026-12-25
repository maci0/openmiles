import { describe, expect, test } from "bun:test";
import { evaluate, explain, parseAction, parseExpr, show, variablesOf } from "../atlas/expr.ts";

const run = (src: string, env: Record<string, number> = {}) => evaluate(parseExpr(src), env);

describe("expressions", () => {
  test.each([
    ["1 + 2 * 3", 7],
    ["(1 + 2) * 3", 9],
    ["10 - 3 - 2", 5],
    ["7 / 2", 3],
    ["-7 / 2", -3],
    ["-7 % 3", -1],
    ["0x10 + 1", 17],
    ["2147483647 + 1", -2147483648],
    ["1 < 2 && 2 < 3", 1],
    ["true && !false", 1],
    ["1 == 2 || 3 != 4", 1],
    ["!(1 && 0)", 1],
    ["1 + 1 == 2", 1],
  ])("%s is %d", (src, want) => {
    expect(run(src)).toBe(want);
  });

  test("reads variables", () => {
    expect(run("loops > 0 && left == 2", { loops: 1, left: 2 })).toBe(1);
    expect([...variablesOf(parseExpr("a + b * a"))]).toEqual(["a", "b"]);
  });

  test("&& and || stop early, so a guard may protect a division", () => {
    expect(run("n != 0 && 10 / n > 1", { n: 0 })).toBe(0);
    expect(() => run("10 / n", { n: 0 })).toThrow("division by zero");
  });

  test.each([
    ["", "expected a value but found the end"],
    ["a +", "found the end at column 4"],
    ["a b", "expected an operator or the end but found 'b'"],
    ["(a", "expected ')'"],
    ["a & b", "unexpected '&' at column 3"],
    ["a = 1", "found '='"],
    ["min(a)", "found '('"],
    ["a.b", "unexpected '.'"],
    ["1.5", "unexpected '1'"],
    ["99999999999", "does not fit a 32-bit integer"],
  ])("refuses %p", (src, message) => {
    expect(() => parseExpr(src)).toThrow(message);
  });

  test("an action is name = expression", () => {
    const a = parseAction("left = left - 1");
    expect(a.target).toBe("left");
    expect(evaluate(a.value, { left: 3 })).toBe(2);
    expect(() => parseAction("left += 1")).toThrow("expected '='");
    expect(() => parseAction("3 = left")).toThrow("expected a variable name");
    expect(() => parseAction("true = 1")).toThrow("expected a variable name");
  });

  test("a guard is explained clause by clause", () => {
    const clauses = explain(parseExpr("bytes > 0 && (loops == 0 || left > 0)"), { bytes: 0, loops: 0, left: 0 });
    expect(clauses).toEqual([
      { text: "bytes > 0", holds: false, values: ["bytes is 0"] },
      { text: "loops == 0 || left > 0", holds: true, values: ["loops is 0", "left is 0"] },
    ]);
  });

  test("printing keeps the source's grouping", () => {
    for (const src of ["(a + b) * c", "!(a || b) && c", "-a - -b", "a == true"]) expect(show(parseExpr(src))).toBe(src);
  });

  test("random input either parses or fails with a message, never otherwise", () => {
    const parts = ["a", "b", "1", "0x", "&&", "||", "!", "(", ")", "-", "%", "=", "==", " ", "\u00e9", "true", "\u0000", "/"];
    let seed = 7;
    const next = (n: number) => {
      seed = (Math.imul(seed, 1103515245) + 12345) & 0x7fffffff;
      return seed % n;
    };
    for (let i = 0; i < 4000; i++) {
      const src = Array.from({ length: next(12) }, () => parts[next(parts.length)]).join("");
      try {
        const e = parseExpr(src);
        expect(show(parseExpr(show(e)))).toBe(show(e));
      } catch (err) {
        expect((err as Error).message).toContain(JSON.stringify(src).slice(1, 3).startsWith("\\") ? "" : src);
      }
    }
  });
});
