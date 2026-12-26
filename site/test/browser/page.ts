// Runs in Chromium: opens pages of the built site in frames of several widths and reports every
// text that leaves the box it was measured for at build time.
type Job = { path: string; widths: number[] };
type Box = { left: number; top: number; right: number; bottom: number };

const HEIGHT = 900;
const inside = (a: Box, b: Box, slack: number) => a.left >= b.left - slack && a.top >= b.top - slack && a.right <= b.right + slack && a.bottom <= b.bottom + slack;
const overlap = (a: Box, b: Box) => Math.min(a.right, b.right) - Math.max(a.left, b.left) > 1 && Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top) > 1;

// Leaves out text that is there for screen readers only.
function textBoxes(el: Element): Box[] {
  const out: Box[] = [];
  const walk = el.ownerDocument.createTreeWalker(el, NodeFilter.SHOW_TEXT);
  for (let n = walk.nextNode(); n; n = walk.nextNode()) {
    if (n.parentElement && getComputedStyle(n.parentElement).clipPath !== "none") continue;
    const range = el.ownerDocument.createRange();
    range.selectNodeContents(n);
    out.push(...[...range.getClientRects()].filter((r) => r.width > 0.5 && r.height > 0.5));
  }
  return out;
}

function problems(doc: Document): string[] {
  const out: string[] = [];
  const root = doc.documentElement;
  if (root.scrollWidth > root.clientWidth) out.push(`scrolls sideways by ${root.scrollWidth - root.clientWidth}px`);
  // Leaves out what a closed <details> holds, which still has a place.
  const seen = (el: Element) => el.getClientRects().length > 0 && el.checkVisibility({ visibilityProperty: true });
  const all = (selector: string) => [...doc.querySelectorAll(selector)].filter(seen);

  for (const row of all(".diagram .row")) {
    const rect = row.querySelector("rect")?.getBoundingClientRect();
    if (rect && [...row.querySelectorAll("tspan")].some((t) => !inside(t.getBoundingClientRect(), rect, 1.5))) out.push(`label "${row.textContent}" leaves its box`);
  }
  for (const node of all(".diagram .node")) {
    const rect = node.querySelector(".box")?.getBoundingClientRect();
    if (rect && [...node.querySelectorAll(".title tspan, .value tspan")].some((t) => !inside(t.getBoundingClientRect(), rect, 1))) out.push(`state "${node.querySelector(".title")?.textContent}" leaves its box`);
  }
  // What clips its text must have room for all of it. The status bar may end in an ellipsis.
  for (const el of all("body *")) {
    if (el.closest("svg") || el.matches("input")) continue;
    const { overflowX, overflowY, clipPath } = getComputedStyle(el);
    if (clipPath !== "none") continue;
    if (overflowX !== "visible" && el.scrollWidth > el.clientWidth + 1 && !el.matches(".win2k-statusbar-pane")) out.push(`<${el.tagName} class="${el.className}"> cuts its content off by ${el.scrollWidth - el.clientWidth}px`);
    if (overflowY === "hidden" && el.scrollHeight > el.clientHeight + 1) out.push(`<${el.tagName} class="${el.className}"> cuts its content off below`);
  }
  // Text stays inside the control, cell, list or window it belongs to.
  for (const el of all("h1, h2, .win2k-tool, .win2k-button, .win2k-titlebar, .win2k-groupbox, .win2k-tree-label, .list td, .list th, .terms dt, .terms dd, .map a, .calls h3, .calls li a, .calls li span, .surprises h3, .surprises li, .log button > span, .readouts > div, .dialog p, .win2k-statusbar b")) {
    const box = el.getBoundingClientRect();
    if (textBoxes(el).some((r) => r.left < box.left - 1 || r.right > box.right + 1)) out.push(`"${el.textContent?.slice(0, 60)}" leaves its box`);
  }
  for (const list of all(".map ul, .win2k-tree, .log ol")) {
    const names = [...list.querySelectorAll("a, summary, button")].filter(seen).map((a) => ({ name: a.textContent, box: a.getBoundingClientRect() }));
    for (const [i, a] of names.entries()) for (const b of names.slice(i + 1)) if (overlap(a.box, b.box)) out.push(`"${a.name}" and "${b.name}" overlap`);
  }
  return out;
}

async function visit(path: string, width: number): Promise<string[]> {
  const frame = document.createElement("iframe");
  Object.assign(frame, { width: String(width), height: String(HEIGHT), src: path });
  document.body.append(frame);
  await new Promise((done) => frame.addEventListener("load", done, { once: true }));
  const doc = frame.contentDocument as Document;
  await doc.fonts.ready;
  const found = problems(doc).map((p) => `${path} at ${width}: ${p}`);
  if (![...doc.fonts].some((f) => f.family.includes("Arimo") && f.status === "loaded")) found.push(`${path} at ${width}: Arimo did not load`);
  frame.remove();
  return found;
}

async function run(): Promise<{ visits: number; found: string[] }> {
  const jobs = (await (await fetch("/jobs")).json()) as Job[];
  const visits = jobs.flatMap((j) => j.widths.map((w) => [j.path, w] as const));
  const found: string[] = [];
  // A few at a time keeps the machine usable.
  const next = visits.values();
  await Promise.all(
    Array.from({ length: 6 }, async () => {
      for (const [path, width] of next) found.push(...(await visit(path, width)));
    }),
  );
  return { visits: visits.length, found: found.sort() };
}

run()
  .catch((e: unknown) => ({ visits: 0, found: [String(e)] }))
  .then((report) => fetch("/report", { method: "POST", body: JSON.stringify(report) }));
