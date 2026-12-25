// Draws a placed machine as SVG: square ink lines that hop where they cross, labels set in the
// line, a double bar on states that end the piece.
import { type Markup, escapeHtml, html, raw } from "./html.ts";
import { CALL, EVENT, type Edge, GUARD, type Layout, type Node, PAD, type Point, type Row, START, TITLE, VALUE, crossings } from "./layout.ts";
import { type Marks, edgeClass, rowClass } from "./marks.ts";
import type { Machine } from "./schema.ts";

const HOP = 5;
const TIP = { long: 11, wide: 5.5 };

// Pulls the end of the line back so that it stops at the base of its arrowhead.
function shorten(points: Point[]): { line: Point[]; tip: string } {
  const end = points.at(-1) as Point;
  const before = points.at(-2) as Point;
  const dx = Math.sign(end.x - before.x);
  const dy = Math.sign(end.y - before.y);
  const base = { x: end.x - dx * TIP.long, y: end.y - dy * TIP.long };
  const tip = `M${end.x},${end.y}L${base.x + dy * TIP.wide},${base.y + dx * TIP.wide}L${base.x - dy * TIP.wide},${base.y - dx * TIP.wide}Z`;
  return { line: [...points.slice(0, -1), { x: end.x - dx * (TIP.long - 2), y: end.y - dy * (TIP.long - 2) }], tip };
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
  const d = trace(line, hops);
  return html`<g class="${edgeClass(e.transitions, e.from, marks)}" data-edge="${e.id}" data-from="${e.from}" data-rows="${e.transitions.join(" ")}"><path class="under" d="${d}"/><path class="line" d="${d}"/><path class="tip" d="${tip}"/></g>`;
}

function lines(text: string[], cls: string, x: number, y: number, lead: number, anchor = "middle"): Markup {
  if (!text.length) return raw("");
  const spans = text.map((t, i) => `<tspan x="${x}" y="${y + i * lead}">${escapeHtml(t)}</tspan>`).join("");
  return raw(`<text class="${cls}" text-anchor="${anchor}">${spans}</text>`);
}

function rowSvg(r: Row, x: number, y: number, w: number, marks: Marks): Markup {
  const top = y + r.y;
  const mid = x + w / 2;
  const style = r.code ? CALL : EVENT;
  const guardTop = top + PAD.row + r.event.length * style.lead;
  return html`<g class="${rowClass(r.index, marks)}" data-t="${r.index}"><rect x="${x}" y="${top}" width="${w}" height="${r.h}"/>${lines(r.event, r.code ? "call" : "event", mid, top + PAD.row + style.lead - 4, style.lead)}${lines(r.guard, "guard", mid, guardTop + GUARD.lead - 4, GUARD.lead)}</g>`;
}

function outline(n: Node, grow = 0): string {
  const x = n.x - grow;
  const y = n.y - grow;
  const r = n.x + n.w + grow;
  const b = n.y + n.h + grow;
  if (n.kind !== "choice") return `M${x},${y}H${r}V${b}H${x}Z`;
  const cut = Math.min(14, n.h / 2);
  const mid = n.y + n.h / 2;
  return `M${x},${mid}L${x + cut},${y}H${r - cut}L${r},${mid}L${r - cut},${b}H${x + cut}Z`;
}

function nodeSvg(n: Node, m: Machine, marks: Marks): Markup {
  const mid = n.x + (n.w - (n.kind === "final" ? 12 : 0)) / 2;
  const title = lines(n.title, "title", mid, n.y + PAD.y + TITLE.lead - 5, TITLE.lead);
  if (n.kind === "any") {
    const b = n.y + n.h;
    const r = n.x + n.w;
    const arm = 9;
    return html`<g class="node any"><path class="slab" d="M${n.x},${n.y}H${r}V${b}H${n.x}Z"/><path class="bracket" d="M${n.x + arm},${n.y}H${n.x}V${b}H${n.x + arm}M${r - arm},${n.y}H${r}V${b}H${r - arm}"/>${title}${n.rows.map((row) => rowSvg(row, n.x + 4, n.y + PAD.y + TITLE.lead + 4, n.w - 8, marks))}</g>`;
  }
  const doc = m.states.find((s) => s.id === n.id)?.doc ?? "";
  const bar = n.kind === "final" ? html`<path class="end" d="M${n.x + n.w - 12},${n.y}V${n.y + n.h}"/><path class="end thick" d="M${n.x + n.w - 4},${n.y}V${n.y + n.h}"/>` : "";
  const value = lines(n.value, "value", mid, n.y + PAD.y + n.title.length * TITLE.lead + VALUE.lead - 3, VALUE.lead);
  return html`<g class="node ${n.kind}${n.id === marks.state ? " is-on" : ""}" data-state="${n.id}"><title>${doc}</title><path class="slab" d="${outline(n)}"/><path class="spot" d="${outline(n)}" transform="translate(6 6)"/><path class="box" d="${outline(n)}"/>${bar}${title}${value}</g>`;
}

export function diagram(m: Machine, l: Layout, marks: Marks, cls: string): Markup {
  const hops = crossings(l);
  const own = (id: string) => hops.filter((h) => h.edge === id);
  const { at, points } = l.start;
  const start = points.length > 1 ? shorten(points) : undefined;
  return html`<svg class="diagram ${cls}" viewBox="0 0 ${l.w} ${l.h}" width="${l.w}" height="${l.h}" role="img" aria-label="State diagram of ${m.title}. The transition table below says the same in words.">
<g class="edges">${start && html`<g class="edge start"><path class="line" d="${trace(start.line, own("^"))}"/><path class="tip" d="${start.tip}"/></g>`}<path class="disc" fill-rule="evenodd" d="M${at.x - START},${at.y}a${START},${START} 0 1 0 ${START * 2},0a${START},${START} 0 1 0 -${START * 2},0ZM${at.x - 3.5},${at.y}a3.5,3.5 0 1 0 7,0a3.5,3.5 0 1 0 -7,0Z"/>${l.edges.map((e) => edgeSvg(e, own(e.id), marks))}</g>
<g class="nodes">${l.nodes.map((n) => nodeSvg(n, m, marks))}</g>
<g class="labels">${l.edges.map((e) => e.rows.length > 0 && html`<rect class="slab" x="${e.label.x}" y="${e.label.y}" width="${e.label.w}" height="${e.label.h}"/>${e.rows.map((r) => rowSvg(r, e.label.x, e.label.y, e.label.w, marks))}`)}</g>
</svg>`;
}
