// A machine drawn as one line of music: a bar per state, as tall as it is busy, on a common
// baseline, and a slur under the line for every step between two of them.
import { type Markup, html, raw } from "./html.ts";
import type { Machine } from "./schema.ts";

export type Signature = { w: number; h: number; base: number; body: Markup };

const n1 = (n: number) => Number(n.toFixed(1));

export function signature(m: Machine, unit: number, up: number, down: number): Signature {
  const bar = unit * 0.5;
  const w = m.states.length * unit - (unit - bar);
  const degree = new Map(m.states.map((s) => [s.id, 0]));
  const pairs = new Map<string, [number, number]>();
  const at = (id: string) => m.states.findIndex((s) => s.id === id);
  for (const t of m.transitions) {
    for (const id of new Set([t.from, t.to])) if (degree.has(id)) degree.set(id, (degree.get(id) ?? 0) + 1);
    if (t.from === "*" || t.to === "*" || t.from === t.to) continue;
    pairs.set(`${t.from} ${t.to}`, [at(t.from), at(t.to)]);
  }
  const most = Math.max(1, ...degree.values());
  const far = Math.max(1, ...[...pairs.values()].map(([a, b]) => Math.abs(a - b)));
  const bars = m.states
    .map((s, i) => {
      const h = n1(up * (0.22 + 0.78 * ((degree.get(s.id) ?? 0) / most)));
      const x = n1(i * unit);
      if (s.kind === "final") return `<path d="M${x},${up - h}h${n1(bar * 0.3)}v${h}h-${n1(bar * 0.3)}zM${n1(x + bar * 0.5)},${up - h}h${n1(bar * 0.5)}v${h}h-${n1(bar * 0.5)}z"/>`;
      if (s.id === m.initial) return `<path class="first" d="M${x},${up - h}h${n1(bar)}v${h}h-${n1(bar)}z"/>`;
      return `<path d="M${x},${up - h}h${n1(bar)}v${h}h-${n1(bar)}z"/>`;
    })
    .join("");
  const gap = Math.max(2, unit * 0.12);
  const slurs = [...pairs.values()]
    .map(([a, b]) => {
      const back = a > b;
      const x1 = n1(Math.min(a, b) * unit + bar / 2);
      const x2 = n1(Math.max(a, b) * unit + bar / 2);
      const depth = n1((down - gap) * (0.25 + 0.75 * (Math.abs(a - b) / far)) * 1.32);
      const top = n1(up + gap);
      return `<path class="slur${back ? " back" : ""}" d="M${x1},${top}C${n1(x1 + (x2 - x1) * 0.16)},${n1(top + depth)} ${n1(x2 - (x2 - x1) * 0.16)},${n1(top + depth)} ${x2},${top}"/>`;
    })
    .join("");
  return { w: n1(w), h: up + down, base: up, body: raw(bars + slurs) };
}

export function signatureSvg(m: Machine, unit: number, up: number, down: number, cls = ""): Markup {
  const s = signature(m, unit, up, down);
  return html`<svg class="signature ${cls}" viewBox="-1 0 ${n1(s.w + 2)} ${s.h}" width="${n1(s.w + 2)}" height="${s.h}" aria-hidden="true" focusable="false">${s.body}</svg>`;
}
