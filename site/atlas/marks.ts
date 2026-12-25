// Which parts of a drawing to emphasise, shared by the built page and the running one.
import type { Sim } from "./sim.ts";

export type Marks = { state: string; live: Set<number>; blocked: Set<number>; last: Set<number> };

// What the drawing should emphasise for a running machine.
export function marksOf(sim: Sim): Marks {
  const live = new Set<number>();
  const blocked = new Set<number>();
  for (const e of sim.events()) {
    if (e.ready >= 0) live.add(e.ready);
    for (const b of e.blocked) blocked.add(b.index);
  }
  return { state: sim.state, live, blocked, last: new Set(sim.log.at(-1)?.steps.map((s) => s.index)) };
}

export function rowClass(index: number, marks: Marks): string {
  return `row${marks.live.has(index) ? " is-live" : ""}${marks.blocked.has(index) ? " is-blocked" : ""}${marks.last.has(index) ? " is-last" : ""}`;
}

export function edgeClass(rows: number[], marks: Marks): string {
  return `edge${rows.some((i) => marks.live.has(i)) ? " is-live" : ""}${rows.some((i) => marks.last.has(i)) ? " is-last" : ""}`;
}
