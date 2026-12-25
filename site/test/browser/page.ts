// Runs in Chromium: opens pages of the built site in frames of several widths and reports every
// text that leaves the box it was measured for at build time.
type Job = { path: string; widths: number[] };
type Box = { left: number; top: number; right: number; bottom: number };

const HEIGHT = 900;
const inside = (a: Box, b: Box, slack: number) => a.left >= b.left - slack && a.top >= b.top - slack && a.right <= b.right + slack && a.bottom <= b.bottom + slack;
const overlap = (a: Box, b: Box) => Math.min(a.right, b.right) - Math.max(a.left, b.left) > 1 && Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top) > 1;

function textBoxes(el: Element): Box[] {
  const range = el.ownerDocument.createRange();
  range.selectNodeContents(el);
  return [...range.getClientRects()].filter((r) => r.width > 0.5 && r.height > 0.5);
}

function problems(doc: Document): string[] {
  const out: string[] = [];
  const root = doc.documentElement;
  if (root.scrollWidth > root.clientWidth) out.push(`scrolls sideways by ${root.scrollWidth - root.clientWidth}px`);
  const seen = (el: Element) => el.getClientRects().length > 0 && getComputedStyle(el).visibility === "visible";
  const all = (selector: string) => [...doc.querySelectorAll(selector)].filter(seen);

  // Letters are allowed a hair of the space their line box keeps above and below them.
  for (const title of all(".shelf b")) {
    const spine = title.closest("a")?.getBoundingClientRect();
    const count = title.nextElementSibling?.getBoundingClientRect();
    const lines = textBoxes(title);
    if (!spine || !count || lines.some((r) => !inside(r, { left: spine.left, right: spine.right, top: spine.top, bottom: count.top }, 1))) out.push(`spine "${title.textContent}" leaves its spine`);
    if (new Set(lines.map((r) => Math.round(r.left))).size > 2) out.push(`spine "${title.textContent}" takes more than two lines`);
  }
  for (const row of all(".diagram .row")) {
    const rect = row.querySelector("rect")?.getBoundingClientRect();
    if (rect && [...row.querySelectorAll("tspan")].some((t) => !inside(t.getBoundingClientRect(), rect, 1.5))) out.push(`label "${row.textContent}" leaves its box`);
  }
  for (const node of all(".diagram .node")) {
    const rect = node.querySelector(".box, .bracket")?.getBoundingClientRect();
    if (rect && [...node.querySelectorAll(".title tspan, .value tspan")].some((t) => !inside(t.getBoundingClientRect(), rect, 1))) out.push(`state "${node.querySelector(".title")?.textContent}" leaves its box`);
  }
  const names = all(".phrase").map((p) => ({ name: p.querySelector(".phrase-name")?.textContent ?? "", box: (p.querySelector(".phrase-name") as Element).getBoundingClientRect(), plate: (p.querySelector(".plate") as Element).getBoundingClientRect() }));
  for (const [i, a] of names.entries()) {
    if (a.box.left < a.plate.left - 1 || a.box.right > a.plate.right + 1) out.push(`map name "${a.name}" is wider than its plate`);
    for (const b of names.slice(i + 1)) if (overlap(a.box, b.box)) out.push(`map names "${a.name}" and "${b.name}" overlap`);
  }
  for (const el of all(".sleeve h1, .masthead h1, .lost h1, .now-state, .band-name")) {
    const box = el.closest("svg svg, .sleeve, .masthead, .lost, .now")?.getBoundingClientRect();
    if (box && textBoxes(el).some((r) => r.left < box.left - 1 || r.right > box.right + 1)) out.push(`"${el.textContent}" is cut off`);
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
  if (![...doc.fonts].some((f) => f.family.includes("Archivo") && f.status === "loaded")) found.push(`${path} at ${width}: Archivo did not load`);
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
