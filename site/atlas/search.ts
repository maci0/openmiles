// The search index and its fuzzy match: letters in order, better together and at word starts.
import { callEntries } from "./calls.ts";
import type { Machine } from "./schema.ts";
import { subsystem } from "./subsystems.ts";

// Short keys: the file holds a few thousand of these. t title, w where, u link, i ink, k kind.
export type Item = { k: "m" | "s" | "e" | "c" | "f"; t: string; w: string; u: string; i: string };

export function searchItems(machines: Machine[]): Item[] {
  const out: Item[] = [];
  for (const m of machines) {
    const { ink, name } = subsystem(m.subsystem);
    out.push({ k: "m", t: m.title, w: name, u: `${m.id}/`, i: ink });
    for (const s of m.states) out.push({ k: "s", t: s.label, w: m.title, u: `${m.id}/#state-${s.id}`, i: ink });
    for (const e of m.events) out.push({ k: "e", t: e.label, w: m.title, u: `${m.id}/#event-${e.id}`, i: ink });
    (m.findings ?? []).forEach((f, i) => {
      out.push({ k: "f", t: f, w: m.title, u: `findings/#${m.id}-${i + 1}`, i: ink });
    });
  }
  for (const c of callEntries(machines)) out.push({ k: "c", t: c.name, w: c.uses.map((u) => u.machine.title).join(", "), u: `calls/#${c.name}`, i: subsystem(c.uses[0]?.machine.subsystem ?? "").ink });
  return out;
}

const WEIGHT: Record<Item["k"], number> = { m: 26, c: 14, s: 8, e: 6, f: 0 };

export function match(text: string, word: string): number {
  const low = text.toLowerCase();
  const at = low.indexOf(word);
  if (at >= 0) return 60 + (at === 0 ? 30 : /[\s_(]/.test(low[at - 1] as string) ? 20 : 0) - Math.min(20, at * 0.2) + (word.length / low.length) * 20;
  if (word.length < 3 || low.length > 60) return -1;
  // The first letter may stand in an earlier word than the one that is meant.
  let best = -1;
  for (let i = low.indexOf(word[0] as string); i >= 0; i = low.indexOf(word[0] as string, i + 1)) best = Math.max(best, along(low, word, i));
  return best > word.length * 2 ? best : -1;
}

function along(low: string, word: string, start: number): number {
  let score = 0;
  let from = start;
  let previous = -2;
  for (const c of word) {
    const i = low.indexOf(c, from);
    if (i < 0) return -1;
    score += i === previous + 1 ? 6 : /[\s_]/.test(low[i - 1] ?? " ") ? 5 : -Math.min(4, i - previous);
    previous = i;
    from = i + 1;
  }
  return score;
}

export function search(items: Item[], query: string, limit = 12): Item[] {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  return items
    .flatMap((item, order) => {
      let score = WEIGHT[item.k];
      for (const w of words) {
        const own = match(item.t, w);
        const s = own >= 0 ? own : match(item.w, w) * 0.4;
        if (s < 0) return [];
        score += s;
      }
      return [{ item, score, order }];
    })
    .sort((a, b) => b.score - a.score || a.order - b.order)
    .slice(0, limit)
    .map((x) => x.item);
}
