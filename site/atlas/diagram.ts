// Draws a placed machine as SVG: plain boxes joined by square lines that hop where they cross,
// each label on the line it belongs to, a second frame inside states that end the run.
import { type Markup, escapeHtml, html, raw } from "./html.ts";
import { CALL, EVENT, type Edge, GUARD, type Layout, type Node, PAD, type Point, type Row, START, TITLE, VALUE, crossings } from "./layout.ts";
import { type Marks, edgeClass, rowClass } from "./marks.ts";
import type { Machine } from "./schema.ts";

const HOP = 4;
const TIP = { long: 8, wide: 4 };

// Pulls the end of the line back so that it stops at the base of its arrowhead.
function shorten(points: Point[]): { line: Point[]; tip: string } {
  const end = points.at(-1) as Point;
  const before = points.at(-2) as Point;
  const dx = Math.sign(end.x - before.x);
  const dy = Math.sign(end.y - before.y);
  const base = { x: end.x - dx * TIP.long, y: end.y - dy * TIP.long };
  const tip = `M${end.x},${end.y}L${base.x + dy * TIP.wide},${base.y + dx * TIP.wide}L${base.x - dy * TIP.wide},${base.y - dx * TIP.wide}Z`;
  return { line: [...points.slice(0, -1), { x: end.x - dx * (TIP.long - 1), y: end.y - dy * (TIP.long - 1) }], tip };
}

function trace(points: Point[], hops: { x: number; y: number }[]): string {
  const first = points[0] as Point;
  let d = `M${first.x},${first.y}`;
  for (const [i, p] of points.slice(1).entries()) {
    const a = points[i] as Point;
    if (a.y === p.y) {
      const dir = Math.sign(p.x - a.x);
      const on = hops.filter((h) => h.y === a.y && (h.x - a.x) * dir > HOP && (p.x - h.x) * dir > HOP).sort((q, r) => (q.x - r.x) * dir);
      let reached = a.x;
      for (const h of on) {
        if ((h.x - reached) * dir < HOP) continue;
        d += `H${h.x - dir * HOP}a${HOP},${HOP} 0 0 ${dir > 0 ? 1 : 0} ${dir * HOP * 2},0`;
        reached = h.x + dir * HOP;
      }
    }
    d += `L${p.x},${p.y}`;
  }
  return d;
}

function edgeSvg(e: Edge, hops: Point[], marks: Marks): Markup {
  if (e.points.length < 2) return raw("");
  const { line, tip } = shorten(e.points);
  return html`<g class="${edgeClass(e.transitions, marks)}" data-edge="${e.id}" data-from="${e.from}" data-rows="${e.transitions.join(" ")}"><path class="line" d="${trace(line, hops)}"/><path class="tip" d="${tip}"/></g>`;
}

function lines(text: string[], cls: string, x: number, y: number, lead: number): Markup {
  if (!text.length) return raw("");
  const spans = text.map((t, i) => `<tspan x="${x}" y="${y + i * lead}">${escapeHtml(t)}</tspan>`).join("");
  return raw(`<text class="${cls}">${spans}</text>`);
}

// A step that can be taken now is drawn as a button: the two corner lines are its bevel.
function rowSvg(r: Row, x: number, y: number, w: number, marks: Marks): Markup {
  const top = y + r.y + 1;
  const h = r.h - 2;
  const mid = x + w / 2;
  const style = r.code ? CALL : EVENT;
  const text = y + r.y + PAD.row;
  return html`<g class="${rowClass(r.index, marks)}" data-t="${r.index}"><rect x="${x}" y="${top}" width="${w}" height="${h}"/><path class="lit" d="M${x + 0.5},${top + h - 0.5}V${top + 0.5}H${x + w - 0.5}"/><path class="dim" d="M${x + 0.5},${top + h - 0.5}H${x + w - 0.5}V${top + 0.5}"/>${lines(r.event, r.code ? "call" : "event", mid, text + style.lead - 4, style.lead)}${lines(r.guard, "guard", mid, text + r.event.length * style.lead + GUARD.lead - 4, GUARD.lead)}</g>`;
}

function outline(n: Node, inset = 0): string {
  const x = n.x + inset;
  const y = n.y + inset;
  const r = n.x + n.w - inset;
  const b = n.y + n.h - inset;
  if (n.kind !== "choice") return `M${x},${y}H${r}V${b}H${x}Z`;
  const cut = Math.min(10, n.h / 2);
  const mid = n.y + n.h / 2;
  return `M${x},${mid}L${x + cut},${y}H${r - cut}L${r},${mid}L${r - cut},${b}H${x + cut}Z`;
}

function nodeSvg(n: Node, m: Machine, marks: Marks): Markup {
  const mid = n.x + n.w / 2;
  const title = lines(n.title, "title", mid, n.y + PAD.y + TITLE.lead - 4, TITLE.lead);
  if (n.kind === "any") return html`<g class="node any"><path class="box" d="${outline(n)}"/>${title}${n.rows.map((row) => rowSvg(row, n.x + 4, n.y + PAD.y + TITLE.lead + 4, n.w - 8, marks))}</g>`;
  const doc = m.states.find((s) => s.id === n.id)?.doc ?? "";
  const value = lines(n.value, "value", mid, n.y + PAD.y + n.title.length * TITLE.lead + VALUE.lead - 2, VALUE.lead);
  return html`<g class="node ${n.kind}${n.id === marks.state ? " is-on" : ""}" data-state="${n.id}"><title>${doc}</title><path class="box" d="${outline(n)}"/>${n.kind === "final" && html`<path class="end" d="${outline(n, 3)}"/>`}${title}${value}</g>`;
}

export function diagram(m: Machine, l: Layout, marks: Marks, cls: string): Markup {
  const hops = crossings(l);
  const own = (id: string) => hops.filter((h) => h.edge === id);
  const { at, points } = l.start;
  const start = points.length > 1 ? shorten(points) : undefined;
  return html`<svg class="diagram ${cls}" viewBox="0 0 ${l.w} ${l.h}" width="${l.w}" height="${l.h}" role="img" aria-label="State diagram of ${m.title}. The table of steps below says the same in words.">
<g class="edges">${start && html`<g class="edge"><path class="line" d="${trace(start.line, own("^"))}"/><path class="tip" d="${start.tip}"/></g>`}<circle class="start" cx="${at.x}" cy="${at.y}" r="${START}"/>${l.edges.map((e) => edgeSvg(e, own(e.id), marks))}</g>
<g class="nodes">${l.nodes.map((n) => nodeSvg(n, m, marks))}</g>
<g class="labels">${l.edges.map((e) => e.rows.length > 0 && html`<rect class="plate" x="${e.label.x}" y="${e.label.y}" width="${e.label.w}" height="${e.label.h}"/>${e.rows.map((r) => rowSvg(r, e.label.x, e.label.y, e.label.w, marks))}`)}</g>
</svg>`;
}
