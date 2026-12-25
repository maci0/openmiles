// Places a machine's states and transitions with ELK at build time. Transitions between the
// same two states share one line and stack their labels, which ELK gives a layer of their own,
// so no label can meet another label or a state.
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { join } from "node:path";
import { isCode } from "./labels.ts";
import type { Machine } from "./schema.ts";
import { type Style, widest, wrap } from "./text.ts";

export type Point = { x: number; y: number };
export type Box = Point & { w: number; h: number };
export type Row = { index: number; event: string[]; code: boolean; guard: string[]; y: number; h: number };
export type Node = Box & { id: string; kind: "normal" | "choice" | "final" | "any"; title: string[]; value: string[]; rows: Row[] };
export type Edge = { id: string; from: string; to: string; transitions: number[]; points: Point[]; label: Box; rows: Row[] };
export type Layout = { w: number; h: number; nodes: Node[]; edges: Edge[]; start: { at: Point; points: Point[] } };
export type Frame = { w: number; h: number; column: boolean };

export const TITLE: Style = { face: "state", size: 23, lead: 22 };
export const VALUE: Style = { face: "mono", size: 10.5, lead: 15 };
export const EVENT: Style = { face: "event", size: 13.5, lead: 16 };
export const CALL: Style = { face: "mono", size: 11, lead: 15 };
export const GUARD: Style = { face: "mono", size: 10.5, lead: 14 };
export const PAD = { x: 16, y: 12, row: 5, label: 9 };
export const START = 11;
const MARGIN = 28;

type ElkShape = { id: string; width: number; height: number; x?: number; y?: number; layoutOptions?: Record<string, string> };
type ElkLabel = { text: string; width: number; height: number; x?: number; y?: number; layoutOptions: Record<string, string> };
type ElkEdge = { id: string; sources: string[]; targets: string[]; labels?: ElkLabel[]; sections?: { startPoint: Point; endPoint: Point; bendPoints?: Point[] }[] };
type ElkGraph = { id: string; width?: number; height?: number; layoutOptions: Record<string, string>; children: ElkShape[]; edges: ElkEdge[] };
type Elk = { layout(graph: ElkGraph): Promise<ElkGraph> };

// elkjs runs in process only when `self` is undefined, and Bun defines it.
function loadElk(): Elk {
  const g = globalThis as { self?: unknown };
  const saved = g.self;
  try {
    g.self = undefined;
    const Elk = createRequire(import.meta.url)("elkjs/lib/elk.bundled.js") as new () => Elk;
    return new Elk();
  } finally {
    g.self = saved;
  }
}
let elk: Elk | undefined;

function rowsOf(m: Machine, indexes: number[], max: number): Row[] {
  let y = 0;
  return indexes.map((index) => {
    const t = m.transitions[index];
    const label = t?.event === undefined ? undefined : (m.events.find((e) => e.id === t.event)?.label ?? t.event);
    const code = label !== undefined && isCode(label);
    const style = code ? CALL : EVENT;
    const event = label === undefined ? [] : wrap(label, style, max);
    const guard = t?.guard === undefined ? (label === undefined ? [plainStep(m, index)] : []) : wrapGuard(t.guard, max);
    const h = event.length * style.lead + guard.length * GUARD.lead + PAD.row * 2;
    const row = { index, event, code, guard, y, h };
    y += h;
    return row;
  });
}

// What an automatic step without a guard says: "otherwise" when a guarded one is tried first.
export function plainStep(m: Machine, index: number): string {
  const from = m.transitions[index]?.from;
  return m.transitions.slice(0, index).some((t) => t.from === from && t.event === undefined) ? "otherwise" : "then";
}

const wrapGuard = (guard: string, max: number) => wrap(`if ${guard}`, GUARD, max);

function rowsBox(rows: Row[]): { w: number; h: number } {
  const w = Math.max(0, ...rows.map((r) => Math.max(widest(r.event, r.code ? CALL : EVENT), widest(r.guard, GUARD))));
  return { w: Math.ceil(w) + PAD.label * 2, h: rows.reduce((n, r) => n + r.h, 0) };
}

type Draft = { nodes: Omit<Node, "x" | "y">[]; edges: Omit<Edge, "points" | "label">[] };

function draft(m: Machine, frame: Frame): Draft {
  const label = frame.column ? 150 : 190;
  const title = frame.column ? 140 : 170;
  const nodes: Draft["nodes"] = m.states.map((s) => {
    const kind = s.kind ?? "normal";
    const lines = wrap(s.label, TITLE, title);
    const value = s.value === undefined ? [] : wrap(s.value, VALUE, title + 10);
    const side = kind === "choice" ? PAD.x + 14 : PAD.x;
    return {
      id: s.id,
      kind,
      title: lines,
      value,
      rows: [],
      w: Math.ceil(Math.max(84, Math.max(widest(lines, TITLE), widest(value, VALUE)) + side * 2)) + (kind === "final" ? 12 : 0),
      h: PAD.y * 2 + lines.length * TITLE.lead + (value.length ? value.length * VALUE.lead + 3 : 0),
    };
  });
  const groups = new Map<string, { from: string; to: string; indexes: number[] }>();
  const internal: number[] = [];
  m.transitions.forEach((t, i) => {
    if (t.to === "*") {
      internal.push(i);
      return;
    }
    const key = `${t.from} ${t.to}`;
    const group = groups.get(key) ?? { from: t.from, to: t.to, indexes: [] };
    group.indexes.push(i);
    groups.set(key, group);
  });
  const usesAny = m.transitions.some((t) => t.from === "*");
  if (usesAny) {
    const rows = rowsOf(m, internal, label);
    const box = rowsBox(rows);
    const lines = ["Any state"];
    nodes.push({ id: "*", kind: "any", title: lines, value: [], rows, w: Math.ceil(Math.max(widest(lines, TITLE) + PAD.x * 2, box.w + 8)), h: PAD.y * 2 + TITLE.lead + (rows.length ? box.h + 2 : 0) });
  }
  const edges = [...groups.values()].map((g, i) => {
    // An automatic step without a guard needs no words: the line says it all.
    const silent = g.indexes.length === 1 && g.indexes.every((t) => m.transitions[t]?.event === undefined && m.transitions[t]?.guard === undefined);
    return { id: `e${i}`, from: g.from, to: g.to, transitions: g.indexes, rows: silent ? [] : rowsOf(m, g.indexes, label) };
  });
  return { nodes, edges };
}

const BASE = {
  "elk.algorithm": "layered",
  "elk.edgeRouting": "ORTHOGONAL",
  "elk.spacing.nodeNode": "26",
  "elk.spacing.edgeNode": "20",
  "elk.spacing.edgeEdge": "14",
  "elk.spacing.edgeLabel": "4",
  "elk.spacing.labelLabel": "10",
  "elk.spacing.labelNode": "10",
  "elk.spacing.nodeSelfLoop": "16",
  "elk.spacing.componentComponent": "40",
  "elk.layered.spacing.nodeNodeBetweenLayers": "26",
  "elk.layered.spacing.edgeNodeBetweenLayers": "16",
  "elk.layered.spacing.edgeEdgeBetweenLayers": "14",
  "elk.layered.thoroughness": "10",
  "elk.padding": `[top=${MARGIN},left=${MARGIN},bottom=${MARGIN},right=${MARGIN}]`,
};

const FOLD = {
  "elk.direction": "RIGHT",
  "elk.layered.wrapping.strategy": "MULTI_EDGE",
  "elk.layered.wrapping.additionalEdgeSpacing": "16",
};

function variants(m: Machine, frame: Frame): Record<string, string>[] {
  const out: Record<string, string>[] = [];
  for (const direction of frame.column ? ["DOWN"] : ["RIGHT", "DOWN"])
    for (const cycles of ["GREEDY", "DEPTH_FIRST", "MODEL_ORDER"])
      for (const placement of ["NETWORK_SIMPLEX", "BRANDES_KOEPF"])
        out.push({ ...BASE, "elk.direction": direction, "elk.layered.nodePlacement.strategy": placement, "elk.layered.cycleBreaking.strategy": cycles });
  // A long chain folds into rows instead of running off the page.
  if (!frame.column && m.states.length > 5)
    for (const aspect of ["1.2", "1.7", "2.4"]) out.push({ ...BASE, ...FOLD, "elk.aspectRatio": aspect });
  return out;
}

// Layouts are slow and depend only on what is drawn, so they are kept between builds.
const CACHE = join(import.meta.dir, "../node_modules/.cache/atlas");
const RECIPE = ["layout.ts", "text.ts", "metrics.json", "../bun.lock"].map((f) => readFileSync(join(import.meta.dir, f), "utf8"));

export async function layout(m: Machine, frame: Frame): Promise<Layout> {
  const drawn = [m.events.map((e) => [e.id, e.label]), m.initial, m.states.map((s) => [s.id, s.label, s.value, s.kind]), m.transitions.map((t) => [t.from, t.to, t.event, t.guard])];
  const key = createHash("sha256").update(JSON.stringify([RECIPE, frame, drawn])).digest("hex").slice(0, 32);
  const path = join(CACHE, `${key}.json`);
  if (existsSync(path)) return JSON.parse(readFileSync(path, "utf8")) as Layout;
  const best = await bestLayout(m, frame);
  mkdirSync(CACHE, { recursive: true });
  writeFileSync(path, JSON.stringify(best));
  return best;
}

async function bestLayout(m: Machine, frame: Frame): Promise<Layout> {
  elk ??= loadElk();
  const d = draft(m, frame);
  let best: Layout | undefined;
  let bestScore = Number.NEGATIVE_INFINITY;
  for (const options of variants(m, frame)) {
    const placed = place(d, await elk.layout(graph(m, d, options)));
    const score = rate(placed, frame);
    if (score > bestScore) {
      best = placed;
      bestScore = score;
    }
  }
  if (!best) throw new Error(`${m.id}: no layout`);
  return best;
}

function graph(m: Machine, d: Draft, layoutOptions: Record<string, string>): ElkGraph {
  const children: ElkShape[] = [
    { id: "^", width: START * 2, height: START * 2, layoutOptions: { "elk.layered.layering.layerConstraint": "FIRST" } },
    ...d.nodes.map((n) => ({ id: n.id, width: n.w, height: n.h })),
  ];
  const edges: ElkEdge[] = [{ id: "^", sources: ["^"], targets: [m.initial] }];
  for (const e of d.edges) {
    const { w, h } = rowsBox(e.rows);
    if (!e.rows.length) edges.push({ id: e.id, sources: [e.from], targets: [e.to] });
    else if (folds(layoutOptions)) {
      // ELK does not fold lines that carry labels, so here a label is a node of its own.
      children.push({ id: `${e.id}#`, width: w, height: h });
      edges.push({ id: e.id, sources: [e.from], targets: [`${e.id}#`] }, { id: `${e.id}+`, sources: [`${e.id}#`], targets: [e.to] });
    } else {
      const label = { text: e.id, width: w, height: h, layoutOptions: { "elk.edgeLabels.inline": "true", "elk.edgeLabels.placement": "CENTER" } };
      edges.push({ id: e.id, sources: [e.from], targets: [e.to], labels: [label] });
    }
  }
  return { id: "root", layoutOptions, children, edges };
}

const folds = (options: Record<string, string>) => "elk.layered.wrapping.strategy" in options;
const round = (n: number) => Math.round(n * 2) / 2;

function place(d: Draft, g: ElkGraph): Layout {
  const shapes = new Map(g.children.map((c) => [c.id, c]));
  const run = (id: string): Point[] => {
    const s = g.edges.find((e) => e.id === id)?.sections?.[0];
    return s ? [s.startPoint, ...(s.bendPoints ?? []), s.endPoint].map((p) => ({ x: round(p.x), y: round(p.y) })) : [];
  };
  const box = (shape: ElkShape | ElkLabel | undefined): Box => ({ x: round(shape?.x ?? 0), y: round(shape?.y ?? 0), w: shape?.width ?? 0, h: shape?.height ?? 0 });
  const start = shapes.get("^");
  return {
    w: Math.ceil(g.width ?? 0),
    h: Math.ceil(g.height ?? 0),
    nodes: d.nodes.map((n) => ({ ...n, ...box(shapes.get(n.id)) })),
    edges: d.edges.map((e) => {
      const label = shapes.get(`${e.id}#`);
      if (label) return { ...e, points: through(run(e.id), run(`${e.id}+`)), label: box(label) };
      return { ...e, points: run(e.id), label: box(g.edges.find((x) => x.id === e.id)?.labels?.[0]) };
    }),
    start: { at: { x: round((start?.x ?? 0) + START), y: round((start?.y ?? 0) + START) }, points: run("^") },
  };
}

// Joins the two halves of a line behind the label that sits between them.
function through(before: Point[], after: Point[]): Point[] {
  const a = before.at(-1);
  const b = after[0];
  if (!a || !b) return [...before, ...after];
  if (a.y === b.y) return [...before.slice(0, -1), ...after.slice(1)];
  const x = round((a.x + b.x) / 2);
  return [...before.slice(0, -1), { x, y: a.y }, { x, y: b.y }, ...after.slice(1)];
}

export type Segment = { edge: string; a: Point; b: Point; horizontal: boolean };

export function segments(l: Layout): Segment[] {
  const of = (edge: string, points: Point[]) =>
    points.slice(1).map((b, i) => {
      const a = points[i] as Point;
      return { edge, a, b, horizontal: a.y === b.y };
    });
  return [...of("^", l.start.points), ...l.edges.flatMap((e) => of(e.id, e.points))];
}

// Where a horizontal run of one line crosses a vertical run of another.
export function crossings(l: Layout): { edge: string; x: number; y: number }[] {
  const all = segments(l);
  const upright = all.filter((s) => !s.horizontal);
  return all
    .filter((s) => s.horizontal)
    .flatMap((h) =>
      upright
        .filter((v) => v.edge !== h.edge && inside(v.a.x, h.a.x, h.b.x) && inside(h.a.y, v.a.y, v.b.y))
        .map((v) => ({ edge: h.edge, x: v.a.x, y: h.a.y })),
    );
}

const inside = (n: number, a: number, b: number) => n > Math.min(a, b) + 5 && n < Math.max(a, b) - 5;

// The larger the drawing sits in its frame the better; crossings, bends and long lines cost.
function rate(l: Layout, frame: Frame): number {
  const fit = frame.column ? Math.min(1, frame.w / l.w) * 3 + Math.min(1, frame.h / l.h) : Math.min(1.15, frame.w / l.w, frame.h / l.h) * 4;
  const length = segments(l).reduce((n, s) => n + Math.abs(s.a.x - s.b.x) + Math.abs(s.a.y - s.b.y), 0);
  const bends = l.edges.reduce((n, e) => n + e.points.length - 2, 0);
  const count = Math.max(1, l.edges.length);
  return fit - (crossings(l).length / count) * 0.5 - (bends / count) * 0.05 - (length / count) * 0.0004;
}
