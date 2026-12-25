// The atlas as one graphic score: a ribbon of ink that runs through every machine and turns at
// the edge of the sheet. A subsystem's name opens its stretch of colour, each machine is a
// phrase of bars on it, its steps are slurs below, and related machines are tied behind.
import { type Markup, html, raw } from "./html.ts";
import type { Machine } from "./schema.ts";
import { signature } from "./signature.ts";
import type { Subsystem } from "./subsystems.ts";
import { type Style, evenly, widest, width, wrap } from "./text.ts";

export type MapDrawing = { w: number; h: number; body: Markup };

type Cell = { ink: string; w: number; machine?: Machine; name?: string };
type Spot = { machine: Machine; ink: string; x: number; y: number; w: number; unit: number };
type Scale = { unit: number; band: number; bars: number; slurs: number; pad: number; type: Style; heads: number; gap: number };

const WIDE: Scale = { unit: 21, band: 96, bars: 76, slurs: 44, pad: 16, type: { face: "state", size: 20, lead: 19 }, heads: 3, gap: 52 };
const TALL: Scale = { unit: 15, band: 66, bars: 50, slurs: 30, pad: 11, type: { face: "state", size: 17, lead: 16 }, heads: 3, gap: 40 };
const SEAM = 3;
const FINIS = 34;

export function drawMap(groups: { sub: Subsystem; machines: Machine[] }[], w: number): MapDrawing {
  const s = w < 800 ? TALL : WIDE;
  // Tails such as that of "g" reach a fifth of the size below the line, to the foot of the band.
  const nameSize = s.band * 0.99;
  const cells: Cell[] = groups.flatMap(({ sub, machines }) => [
    { ink: sub.ink, name: sub.name, w: width(sub.name, { face: "state", size: nameSize, lead: 0 }) + s.pad * 2 },
    ...machines.map((machine) => ({ ink: sub.ink, machine, w: cellWidth(machine, s) })),
  ]);

  const rows: Cell[][] = [[]];
  let used = 0;
  for (const [i, c] of cells.entries()) {
    const row = rows.at(-1) as Cell[];
    // A name never ends a line: it moves on with its first machine.
    const need = c.name ? c.w + (cells[i + 1]?.w ?? 0) : c.w;
    if (row.length && used + need > w) {
      rows.push([c]);
      used = c.w;
    } else {
      row.push(c);
      used += c.w;
    }
  }

  const spots: Spot[] = [];
  const bands: Markup[] = [];
  let y = 0;
  rows.forEach((row, r) => {
    const natural = row.reduce((n, c) => n + (c.name ? 0 : c.w), 0);
    const names = row.reduce((n, c) => n + (c.name ? c.w : 0), 0);
    // Every line is set to the full measure, except a short last one.
    const last = r === rows.length - 1;
    const stretch = Math.min(last ? 1.25 : 2.2, (w - names - (last ? FINIS : 0)) / natural);
    const lines = Math.max(1, ...row.map((c) => (c.machine ? wrap(c.machine.title, s.type, c.w * stretch - s.pad).length : 0)));
    const top = y + lines * s.type.lead + 14;
    let x = 0;
    row.forEach((c, i) => {
      const end = i === row.length - 1 && r < rows.length - 1 ? w : x + c.w * (c.name ? 1 : stretch);
      const next = row[i + 1];
      const seam = next && next.ink === c.ink && c.name ? 0 : SEAM;
      bands.push(html`<path data-ink="${c.ink}" class="band" d="M${f(x)},${f(top)}H${f(end - (next ? seam : 0))}v${s.band}H${f(x)}z"/>`);
      if (c.name) bands.push(html`<svg x="${f(x)}" y="${f(top)}" width="${f(c.w)}" height="${s.band}" overflow="hidden"><text data-ink="${c.ink}" class="band-name" x="${s.pad}" y="${f(s.band - nameSize * 0.2)}" font-size="${f(nameSize)}">${c.name}</text></svg>`);
      if (c.machine) spots.push({ machine: c.machine, ink: c.ink, x, y: top, w: end - x - (next ? seam : 0), unit: s.unit * Math.min(stretch, 1.6) });
      x = end;
    });
    if (r === rows.length - 1) bands.push(html`<path class="finis" d="M${f(x + 8)},${f(top)}h4v${s.band}h-4zM${f(x + 18)},${f(top)}h14v${s.band}h-14z"/>`);
    y = top + s.band + s.slurs + s.gap;
  });

  const at = new Map(spots.map((p) => [p.machine.id, p]));
  const seen = new Set<string>();
  const ties = spots.flatMap((p) =>
    (p.machine.related ?? []).flatMap((id) => {
      const other = at.get(id);
      const key = [p.machine.id, id].sort().join(" ");
      if (!other || seen.has(key)) return [];
      seen.add(key);
      return [tie(p, other, s)];
    }),
  );
  return { w, h: Math.ceil(y), body: html`<g class="ties">${ties}</g><g class="bands">${bands}</g><g class="ties raised" data-raised></g><g class="phrases">${spots.map((p) => phrase(p, s))}</g>` };
}

const f = (n: number) => Number(n.toFixed(1));

function cellWidth(m: Machine, s: Scale): number {
  const longest = widest(m.title.split(" "), s.type);
  // Wide enough to set the title in the lines a head may have.
  const title = width(m.title, s.type) / s.heads + longest * 0.45;
  return Math.max(m.states.length * s.unit + s.pad * 1.4, longest + s.pad * 1.5, title + s.pad);
}

function tie(a: Spot, b: Spot, s: Scale): Markup {
  const x1 = a.x + a.w / 2;
  const x2 = b.x + b.w / 2;
  const y1 = a.y + s.band / 2;
  const y2 = b.y + s.band / 2;
  const drop = s.band / 2 + s.slurs + s.gap * 0.75;
  const d = a.y === b.y ? `C${f(x1)},${f(y1 + drop * 1.33)} ${f(x2)},${f(y2 + drop * 1.33)}` : `C${f(x1)},${f(y1 + (y2 - y1) * 0.55)} ${f(x2)},${f(y2 - (y2 - y1) * 0.55)}`;
  return html`<path data-tie="${a.machine.id} ${b.machine.id}" d="M${f(x1)},${f(y1)}${d} ${f(x2)},${f(y2)}"/>`;
}

function phrase(p: Spot, s: Scale): Markup {
  const m = p.machine;
  const sig = signature(m, p.unit, s.bars, s.slurs);
  const head = evenly(m.title, s.type, p.w - s.pad * 0.6);
  const top = p.y - 9 - (head.length - 1) * s.type.lead;
  // Each line stands on a plate of stock, so that no tie runs through a name.
  const plates = head.map((line, i) => `M${f(p.x)},${f(top + i * s.type.lead - s.type.size * 0.84)}h${f(width(line, s.type) + 6)}v${f(s.type.size * 1.12)}H${f(p.x)}z`).join("");
  const words = head.map((line, i) => html`<tspan x="${f(p.x + 2)}" y="${f(top + i * s.type.lead)}">${line}</tspan>`);
  return html`<a class="phrase" data-ink="${p.ink}" data-id="${m.id}" href="../${m.id}/"><title>${m.title}: ${m.summary}</title><path class="hit" d="M${f(p.x)},${f(top - s.type.lead)}h${f(p.w)}V${f(p.y + s.band + s.slurs)}h-${f(p.w)}z"/><path class="light" d="M${f(p.x)},${f(p.y)}h${f(p.w)}v${s.band}h-${f(p.w)}z"/><g class="bars" transform="translate(${f(p.x + s.pad * 0.7)} ${f(p.y + s.band - s.bars)})">${sig.body}</g><path class="plate" d="${plates}"/><text class="phrase-name" font-size="${s.type.size}">${raw(words.join(""))}</text></a>`;
}
