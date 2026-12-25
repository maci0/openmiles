import { describe, expect, test } from "bun:test";
import { explore } from "../atlas/explore.ts";
import type { Machine } from "../atlas/schema.ts";
import { Sim, decodeRun, encodeRun } from "../atlas/sim.ts";
import { voice } from "./fixture.ts";

describe("simulator", () => {
  test("takes the first step whose guard holds, then the automatic ones", () => {
    const sim = new Sim(voice());
    expect(sim.fire("load")?.steps.map((s) => s.index)).toEqual([0]);
    sim.fire("start");
    expect(sim.env.left).toBe(2);
    const end = sim.fire("data-end");
    expect(end?.steps.map((s) => s.to)).toEqual(["at-end", "playing"]);
    expect(end?.changes).toEqual([{ name: "left", from: 2, to: 1 }]);
    sim.fire("data-end");
    expect(sim.state).toBe("done");
    expect(sim.env.ended).toBe(1);
  });

  test("falls through to a later step when a guard fails", () => {
    const sim = new Sim(voice());
    sim.set("bytes", 0);
    expect(sim.fire("load")?.steps[0]?.index).toBe(1);
    expect(sim.state).toBe("empty");
  });

  test("says which events run and why others do not", () => {
    const m = voice();
    m.transitions.splice(1, 1);
    const sim = new Sim(m);
    sim.set("bytes", 0);
    const load = sim.events().find((e) => e.id === "load");
    expect(load?.ready).toBe(-1);
    expect(load?.blocked[0]?.clauses).toEqual([{ text: "bytes > 0", holds: false, values: ["bytes is 0"] }]);
    expect(sim.fire("load")).toBeUndefined();
    expect(sim.events().map((e) => e.id)).toEqual(["load", "release"]);
  });

  test("a wildcard leaves every state but a final one", () => {
    const sim = new Sim(voice());
    sim.fire("release");
    expect(sim.state).toBe("released");
    expect(sim.isFinal()).toBe(true);
    expect(sim.events()).toEqual([]);
  });

  test("a wildcard to a wildcard runs its actions and stays", () => {
    const m = voice();
    m.transitions.push({ from: "*", to: "*", event: "stop", actions: ["ended = 1"], doc: "", src: { file: "", at: "" } });
    const sim = new Sim(m);
    sim.fire("stop");
    expect([sim.state, sim.env.ended]).toEqual(["empty", 1]);
  });

  test("setting an input can start an automatic step", () => {
    const m = voice();
    m.transitions.push({ from: "empty", to: "done", guard: "bytes == 7", doc: "", src: { file: "", at: "" } });
    const sim = new Sim(m);
    expect(sim.set("bytes", 7)?.steps.map((s) => s.to)).toEqual(["done"]);
  });

  test("inputs keep to their range and nothing else can be set", () => {
    const sim = new Sim(voice());
    sim.set("loop_count", 99);
    expect(sim.env.loop_count).toBe(8);
    expect(sim.set("left", 3)).toBeUndefined();
    expect(sim.set("loop_count", 1.5)).toBeUndefined();
  });

  test("stepping back restores state and values, reset starts over", () => {
    const sim = new Sim(voice());
    const before = { ...sim.env };
    sim.fire("load");
    sim.fire("start");
    sim.set("loop_count", 5);
    expect(sim.rewind()).toBe(true);
    expect([sim.state, sim.env.loop_count, sim.log.length]).toEqual(["playing", 2, 2]);
    sim.rewind(1);
    expect(sim.state).toBe("ready");
    sim.rewind(0);
    expect([sim.state, sim.env, sim.canGoBack()]).toEqual(["empty", before, false]);
    expect(sim.rewind()).toBe(false);
  });

  test("a loop of automatic steps stops with an explanation", () => {
    const m = voice();
    for (const [from, to] of [["ready", "done"], ["done", "ready"]] as const) m.transitions.push({ from, to, doc: "", src: { file: "", at: "" } });
    expect(new Sim(m).fire("load")?.error).toBe("stopped after 64 automatic steps");
  });

  test("a run survives the trip through a link", () => {
    const sim = new Sim(voice());
    sim.fire("load");
    sim.set("loop_count", 3);
    sim.fire("start");
    const text = encodeRun(sim.log);
    expect(text).toBe("load,loop_count=3,start");
    const again = new Sim(voice());
    for (const move of decodeRun(text)) again.play(move);
    expect([again.state, again.env]).toEqual([sim.state, sim.env]);
    expect(decodeRun("a=b,,x=1e9,ok")).toEqual([{ event: "ok" }]);
  });

  test("exploring finds dead steps, stuck choices and values out of range", () => {
    expect(explore(voice())).toMatchObject({ unseenStates: [], untaken: [], problems: [] });
    const m: Machine = voice();
    Object.assign(m.transitions[8] as object, { guard: "left > 100" });
    Object.assign(m.transitions[9] as object, { guard: "left < 0" });
    const s = explore(m);
    expect(s.untaken).toContain(8);
    expect(s.problems.join()).toContain("choice state at-end has no way out");
  });
});
