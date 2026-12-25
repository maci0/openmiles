import { describe, expect, test } from "bun:test";
import { crossings, layout, segments } from "../atlas/layout.ts";
import type { Box, Layout } from "../atlas/layout.ts";
import { surveyWarnings } from "../atlas/explore.ts";
import { DATA, loadAtlas } from "../atlas/load.ts";
import { TALL, WIDE } from "../atlas/build.ts";
import { SUBSYSTEMS } from "../atlas/subsystems.ts";

// Loading already checks every rule and citation, and throws with the list of what is broken.
const { machines, sources } = loadAtlas(DATA);

describe("the atlas data", () => {
  test("every step and source resolves to a line", () => {
    for (const m of machines) {
      for (const t of m.transitions) expect(sources.cite(t.src.file, t.src.at)).toHaveProperty("line");
      for (const s of m.sources) expect(sources.symbol(s.file, s.symbol)).toHaveProperty("line");
    }
  });

  test("every subsystem has a place in the tree, a line about it and a VGA colour of its own", () => {
    const used = new Set(machines.map((m) => m.subsystem));
    for (const id of used) expect(SUBSYSTEMS.find((s) => s.id === id)?.about.length ?? 0).toBeGreaterThan(20);
    const vga = ["maroon", "green", "olive", "navy", "purple", "teal", "gray", "red", "lime", "yellow", "blue", "fuchsia", "aqua"];
    expect(SUBSYSTEMS.map((s) => s.colour).filter((c) => !vga.includes(c))).toEqual([]);
    expect(new Set(SUBSYSTEMS.map((s) => s.colour)).size).toBe(SUBSYSTEMS.length);
    expect(SUBSYSTEMS.filter((s) => !used.has(s.id))).toEqual([]);
  });

  test.each(machines.map((m) => [m.id, m] as const))(
    "%s runs without a dead step, a stuck choice or a value out of range",
    (_, m) => {
      expect(surveyWarnings(m, 2500)).toEqual([]);
    },
    30_000,
  );

  test.each(machines.map((m) => [m.id, m] as const))(
    "%s is drawn without a collision",
    async (_, m) => {
      for (const frame of [WIDE, TALL]) expect(collisions(await layout(m, frame))).toEqual([]);
    },
    60_000,
  );
});

const apart = (a: Box, b: Box, room: number) => a.x + a.w + room <= b.x || b.x + b.w + room <= a.x || a.y + a.h + room <= b.y || b.y + b.h + room <= a.y;

function collisions(l: Layout): string[] {
  const out: string[] = [];
  const labels = l.edges.filter((e) => e.rows.length).map((e) => ({ id: `label ${e.id}`, edge: e.id, box: e.label }));
  const boxes = [...labels, ...l.nodes.map((n) => ({ id: `state ${n.id}`, edge: "", box: n as Box }))];
  boxes.forEach((a, i) => {
    if (a.box.x < 0 || a.box.y < 0 || a.box.x + a.box.w > l.w || a.box.y + a.box.h > l.h) out.push(`${a.id} is cut off`);
    for (const b of boxes.slice(i + 1)) if (!apart(a.box, b.box, 4)) out.push(`${a.id} meets ${b.id}`);
  });
  // A line may only pass behind its own label.
  for (const s of segments(l))
    for (const { id, edge, box } of labels) {
      const line = { x: Math.min(s.a.x, s.b.x), y: Math.min(s.a.y, s.b.y), w: Math.abs(s.a.x - s.b.x), h: Math.abs(s.a.y - s.b.y) };
      if (edge !== s.edge && !apart(line, box, 0)) out.push(`line ${s.edge} runs through ${id}`);
    }
  for (const e of l.edges) if (e.points.length < 2) out.push(`${e.id} has no line`);
  for (const c of crossings(l)) if (!Number.isFinite(c.x + c.y)) out.push("a crossing has no place");
  return out;
}
