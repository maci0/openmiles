// GitHub Pages serves 404.html for a missing address at any depth, so this page alone names its
// base; every address in it is then relative to the front of the site.
import { html, raw } from "./html.ts";
import { type Context, bundle, shell } from "./pages.ts";
import { fitted } from "./title.ts";

// The bars of the M in the wordmark: left edge and height, on a square of 72.4.
const BARS = [
  { x: 0, h: 72.4 },
  { x: 15.5, h: 53.6 },
  { x: 31, h: 34.8 },
  { x: 46.5, h: 53.6 },
  { x: 62, h: 72.4 },
];
const BAR = 10.3;
const FLOOR = 72.4;

export function notFound(c: Context): string {
  const title = "Nothing on this groove";
  const body = html`
<div class="lost">
<div class="lost-words">
<h1 style="${fitted(title)}">${title}</h1>
<p>The page you asked for is not in the catalogue. Search above for a call or a machine, or start again from here.</p>
<div data-near hidden></div>
<ul class="lost-ways"><li><a href="atlas/">State machine atlas</a></li><li><a href="atlas/map/">The whole score</a></li><li><a href="atlas/calls/">Calls</a></li><li><a href="./">Front of the sleeve</a></li></ul>
</div>
<svg class="lost-mark" viewBox="-1 -1 74.3 73.4" aria-hidden="true">${BARS.map(({ x, h }) => raw(`<path class="ghost" d="M${x} ${FLOOR}V${(FLOOR - h).toFixed(1)}H${x + BAR}V${FLOOR}"/>`))}${BARS.map(({ x, h }, i) => raw(`<rect class="level" style="--i:${i}" x="${x}" y="${(FLOOR - h).toFixed(1)}" width="${BAR}" height="${h}"/>`))}</svg>
</div>`;
  return shell(c, {
    path: "",
    title: `${title}: OpenMiles`,
    description: "This address is not in the OpenMiles catalogue. Search the state machine atlas or start from the front.",
    ink: "vermilion",
    cls: "lost-page",
    lost: true,
    body,
    scripts: bundle(c, ""),
  }).html;
}
