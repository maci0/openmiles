// GitHub Pages serves 404.html for a missing address at any depth, so this page alone names its
// base; every address in it is then relative to the front of the site.
import { html } from "./html.ts";
import { type Context, shell } from "./pages.ts";

export function notFound(c: Context): string {
  const body = html`
<div class="desk">
<div class="win2k-window win2k-msgbox dialog">
<div class="win2k-titlebar"><h1 class="win2k-titlebar-text">Page not found</h1></div>
<div class="win2k-content">
<div class="win2k-msgbox-text"><img src="shared/icons/warning.svg" alt="" width="32" height="32"><p>There is no page at this address<span data-missing></span>. It may have moved, or the link may be mistyped.</p></div>
<div data-suggest hidden></div>
<p class="win2k-buttons"><a class="win2k-button win2k-default" href="atlas/">Contents</a><a class="win2k-button" href="atlas/map/">Map</a><a class="win2k-button" href="atlas/calls/">Calls</a><a class="win2k-button" href="./">OpenMiles home</a></p>
</div>
</div>
</div>`;
  return shell(c, {
    path: "",
    title: "Page not found: OpenMiles",
    description: "There is no page at this address. Search the state machine atlas or start from the OpenMiles home page.",
    lost: true,
    body,
    status: html`<p class="win2k-statusbar-pane">Page not found</p>`,
  }).html;
}
