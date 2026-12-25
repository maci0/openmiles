// GitHub Pages serves 404.html for a missing address at any depth, so this page alone names its
// base; every address in it is then relative to the front of the site.
import { html } from "./html.ts";
import { type Context, shell } from "./pages.ts";

export function notFound(c: Context): string {
  const body = html`
<div class="desk">
<div class="window dialog">
<h1 class="title-bar">Page not found</h1>
<div class="dialog-body">
<p>There is no page at this address<span data-missing></span>. It may have moved, or the link may be mistyped.</p>
<div data-suggest hidden></div>
<p class="dialog-row"><a class="button default" href="atlas/">Contents</a><a class="button" href="atlas/map/">Map</a><a class="button" href="atlas/calls/">Calls</a><a class="button" href="./">OpenMiles home</a></p>
</div>
</div>
</div>`;
  return shell(c, {
    path: "",
    title: "Page not found: OpenMiles",
    description: "There is no page at this address. Search the state machine atlas or start from the OpenMiles home page.",
    lost: true,
    body,
    status: html`<p class="grow">Page not found</p>`,
  }).html;
}
