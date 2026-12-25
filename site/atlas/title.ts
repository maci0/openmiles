// Sizes a display line to its field: the width of the title in em when it is set on one or
// two lines, so that CSS can divide the field by it.
import { type Markup, html, raw } from "./html.ts";
import { type Style, width } from "./text.ts";

const EM: Style = { face: "state", size: 1, lead: 1 };

function narrowest(title: string, lines: number): number {
  const words = title.split(" ").map((w) => width(w, EM));
  const space = width(" ", EM);
  for (let max = Math.max(...words); ; max += 0.05) {
    let used = 1;
    let x = -space;
    for (const w of words) {
      if (x + space + w > max + 1e-9) {
        used++;
        x = w;
      } else x += space + w;
    }
    if (used <= lines) return max;
  }
}

export function fitted(title: string): Markup {
  return raw([1, 2].map((n) => `--w${n}:${(narrowest(title, n) + 0.04).toFixed(2)}`).join(";"));
}

// The title of a page. Letters that hang below the line need more room under them.
export const heading = (title: string): Markup => html`<h1${/[gjpqy]/.test(title) && raw(' class="deep"')} style="${fitted(title)}">${title}</h1>`;
